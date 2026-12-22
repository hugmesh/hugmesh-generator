#!/usr/bin/env bash
# ── image-gen worker: RELEASE_TAG reaches the builders that take --release-tag ──
# Since #530 an ENV=prod build has no default release tag: x86, rpi5 and the
# Orange Pi 5 / 4 LTS cluster node roles refuse to start without --release-tag,
# because every floating first-party image the live cluster serves is pinned to
# it. The worker (docker/build-image.sh) runs ENV=prod by default, so it must be
# able to pass one. It takes RELEASE_TAG from its image ENV (Dockerfile.image-gen
# ARG) or the Job env and appends --release-tag LAST, only to the builders that
# parse it:
#
#   * x86 / rpi5 + RELEASE_TAG set     -> argv ends with --release-tag <tag>.
#   * RELEASE_TAG unset (the default)  -> argv carries NO --release-tag
#                                         (byte-identical to before).
#   * frite (no --release-tag flag)    -> nothing appended.
#   * Orange Pi 5 / 4 LTS              -> appended for a node role (--role in
#                                         the argv), not for the desktop, which
#                                         refuses every cluster choice.
#
# Exercised through the real worker in BUILD_IMAGE_SH_PRINT_ONLY (no build runs).
# Usage: tests/build-image-release-tag.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEN="$(cd "$HERE/.." && pwd)"
BUILD_IMAGE_SH="$GEN/docker/build-image.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0

# worker IMAGE_TYPE HARDWARE_CLASS RELEASE_TAG("" = unset)
worker() {
  local -a extra=()
  [ -n "$3" ] && extra=(RELEASE_TAG="$3")
  env -u RELEASE_TAG GENERATOR_DIR="$GEN" IMAGE_TYPE="$1" HARDWARE_CLASS="$2" \
    BUILD_IMAGE_SH_PRINT_ONLY=1 BUILD_ID="ABC12345-de6-7890" TARGET_USER="acme/alice" \
    DOMAIN="tenant.example" INGEST_URL="http://ingest.invalid" \
    ARTIFACT_DIR="/artifacts/build-ABC12345-de6-7890" SSH_KEYS_ALLOWED=false \
    SCRATCH_PARENT="$work/scratch" JOBS=4 "${extra[@]}" \
    sh "$BUILD_IMAGE_SH" >"$work/out" 2>&1
}
argv() { awk '/__BUILDER_ARGV_BEGIN__/{f=1;next} /__BUILDER_ARGV_END__/{f=0} f' "$work/out"; }

# check NAME IMAGE_TYPE HARDWARE_CLASS RELEASE_TAG BUILDER WANT(present|absent)
check() {
  local name="$1" rc=0
  worker "$2" "$3" "$4" || rc=$?
  if [ "$rc" -ne 0 ] || ! argv | grep -- "$5" >/dev/null; then
    echo "FAIL [$name] no $5 argv (exit $rc)"; sed 's/^/    | /' "$work/out"; fail=1; return
  fi
  local n last2
  n="$(argv | grep -cxF -- '--release-tag' || true)"
  last2="$(argv | tail -2 | tr '\n' ' ')"
  if [ "$6" = present ]; then
    if [ "$n" = 1 ] && [ "$last2" = "--release-tag $4 " ]; then
      echo "ok  [$name] argv ends with --release-tag $4"
    else echo "FAIL [$name] expected one trailing --release-tag $4 (count=$n, tail='$last2')"; fail=1; fi
  else
    if [ "$n" = 0 ]; then echo "ok  [$name] no --release-tag in the argv"
    else echo "FAIL [$name] unexpected --release-tag in the argv (count=$n)"; fail=1; fi
  fi
}

echo "── legacy channel ──"
check x86-tag      primary ""                     0.5.0-beta.1 build-x86-host-stage4.sh present
check x86-no-tag   primary ""                     ""           build-x86-host-stage4.sh absent
check rpi5-tag     primary rpi5.backend.rpi5.8gb  0.5.0-beta.1 build-rpi5-stage4.sh     present
check frite-tag    client  frite                  0.5.0-beta.1 build-frite-stage4.sh    absent

echo "── builder_takes_release_tag (the Orange Pi role split) ──"
fn="$work/fn.sh"
sed -n '/^builder_takes_release_tag() {/,/^}/p' "$BUILD_IMAGE_SH" >"$fn"
if [ ! -s "$fn" ]; then echo "FAIL builder_takes_release_tag not found in build-image.sh"; fail=1; else
  takes() { sh -c ". '$fn'; builder_takes_release_tag \"\$@\"" sh "$@"; }
  for c in "yes ./build-orangepi5-stage4.sh -w x --role pki --ram-gb 8" \
           "no ./build-orangepi5-stage4.sh -w x --flavor installer" \
           "yes ./build-orangepi4-lts-stage4.sh --role frontend" \
           "no ./build-orangepi4-lts-stage4.sh --flavor live" \
           "yes /opt/g/build-x86-host-stage4.sh --role pki" \
           "yes ./build-rpi5-stage4.sh --role desktop" \
           "no ./build-jetson-stage4.sh --role edge-ai" \
           "no ./build-orangepi-zero3-stage4.sh --role x"; do
    set -- $c; want="$1"; shift
    if takes "$@"; then got=yes; else got=no; fi
    if [ "$got" = "$want" ]; then echo "ok  [takes] $*: $got"
    else echo "FAIL [takes] $*: want $want, got $got"; fail=1; fi
  done
fi

# Control: the check above must be able to fail. Strip the append from a copy of
# the worker and the x86 case must lose its --release-tag.
ctl="$work/build-image-ctl.sh"
sed 's|set -- "\$@" --release-tag "\$RELEASE_TAG"|:|' "$BUILD_IMAGE_SH" >"$ctl"
BUILD_IMAGE_SH="$ctl" worker primary "" 0.5.0-beta.1 || true
if argv | grep -xF -- '--release-tag' >/dev/null; then
  echo "FAIL [control] the stripped worker still passed --release-tag (the check is vacuous)"; fail=1
elif argv | grep build-x86-host-stage4.sh >/dev/null; then
  echo "ok  [control] without the append the x86 argv has no --release-tag"
else echo "FAIL [control] the stripped worker assembled no argv"; sed 's/^/    | /' "$work/out"; fail=1; fi

[ "$fail" -eq 0 ] && echo "build-image-release-tag: all checks passed" || echo "build-image-release-tag: FAILED"
exit "$fail"

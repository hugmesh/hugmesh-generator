#!/usr/bin/env bash
# release-rerun-org-sweep.sh: run the re-run signing harness on every image repo's
# release workflow (hugmesh-generator#861).
#
# CI runs the harness on this repo's mesh-node workflow only
# (tests/scripts/test-release-rerun-signing.sh). The other repos' workflows live in
# their own repositories, so this sweep is run by hand, offline, against checkouts of
# them:
#
#   release-rerun-org-sweep.sh DIR
#
# where DIR holds one checkout per repository, named without the "hugmesh-" prefix
# (DIR/wiki-ui, DIR/gateway, ...). Only .github/workflows is read. A checkout that is
# missing is reported as such, never as a pass.
#
# Each line of the table below is one workflow and the options it needs:
#   --expect refuse   the repo refuses a re-run over a published version (mod-bff
#                     shape): the image stays unsigned until the next version, but no
#                     Release and no :latest is ever created over it.
#   --expect repair   a re-run (Re-run failed jobs, or a dispatch on the tag) signs the
#                     digest this commit already published, then creates the Release.
#   --stub-step NAME  a check before the push that needs the network or a real image
#                     (cross-repo package read, base-image pull, boot test). The
#                     harness refuses to stub any step of the push/sign path.
#   --tag-prefix P    the git tag prefix, when it is not v (web-v for the web images).
# Every job other than version, the image job and github-release is stubbed green.
#
# Exit 0 when every workflow holds, 1 when one does not, 2 when one could not be run.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
harness="$here/release_rerun_harness.py"
dir="${1:?usage: release-rerun-org-sweep.sh DIR}"

PF="--stub-step|Preflight, cross-repo package read"
RC="--stub-step|Re-check the floating tags against origin|--version-output|tags={tags_csv}|--version-output|latest={latest}"
GW="--stub-step|Check the base image can be pulled|--version-output|gateway_image=ghcr.io/hugmesh/hugmesh-gateway:0.6.2"
GAMES_TESTS="--stub-job|test-backend|--stub-job|test-frontend|--stub-job|test-games-js|--stub-job|test-rust-cores"

# repo|workflow|image|expect|extra options, "|"-separated
TABLE="
akkoma|release.yml|ghcr.io/hugmesh/hugmesh-akkoma|repair|
akkoma|release-web.yml|ghcr.io/hugmesh/hugmesh-akkoma-web|repair|--tag-prefix|web-v
tuwunel|release.yml|ghcr.io/hugmesh/hugmesh-tuwunel|repair|--stub-job|build|--artifact|/tmp/digests/amd64|--artifact|/tmp/digests/arm64
tuwunel|release-web.yml|ghcr.io/hugmesh/hugmesh-tuwunel-web|repair|--tag-prefix|web-v
forum-api|release.yml|ghcr.io/hugmesh/hugmesh-forum-api|repair|
api-docs|release.yml|ghcr.io/hugmesh/hugmesh-api-docs|repair|
host-shell|release.yml|ghcr.io/hugmesh/hugmesh-host-shell|repair|
character-studio-ui|release.yml|ghcr.io/hugmesh/hugmesh-character-studio-ui|refuse|
admin-ui|release.yml|ghcr.io/hugmesh/hugmesh-admin-ui|repair|
forum-ui|release.yml|ghcr.io/hugmesh/hugmesh-forum-ui|repair|
home-ui|release.yml|ghcr.io/hugmesh/hugmesh-home-ui|repair|
login-ui|release.yml|ghcr.io/hugmesh/hugmesh-login-ui|repair|
mastodon-ui|release.yml|ghcr.io/hugmesh/hugmesh-mastodon-ui|repair|
matrix-ui|release.yml|ghcr.io/hugmesh/hugmesh-matrix-ui|repair|
mod-ui|release.yml|ghcr.io/hugmesh/hugmesh-mod-ui|repair|
owncast-ui|release.yml|ghcr.io/hugmesh/hugmesh-owncast-ui|repair|
superadmin-service-catalog-ui|release.yml|ghcr.io/hugmesh/hugmesh-superadmin-service-catalog-ui|repair|
tube-ui|release.yml|ghcr.io/hugmesh/hugmesh-tube-ui|repair|
user-ui|release.yml|ghcr.io/hugmesh/hugmesh-user-ui|repair|
user-mesh-ui|release.yml|ghcr.io/hugmesh/hugmesh-user-mesh-ui|repair|
wiki-ui|release.yml|ghcr.io/hugmesh/hugmesh-wiki-ui|repair|
homeassistant|release.yml|ghcr.io/hugmesh/hugmesh-homeassistant|repair|--stub-step|Test the start-up renderer before pushing the image|--stub-step|Boot-test the image before pushing it
discord-bridge|release.yml|ghcr.io/hugmesh/hugmesh-discord-bridge|repair|--stub-step|Check the image refuses bad settings
gateway|release.yml|ghcr.io/hugmesh/hugmesh-gateway|repair|$PF
fe-gateway|release.yml|ghcr.io/hugmesh/hugmesh-fe-gateway|repair|$GW
be-gateway|release.yml|ghcr.io/hugmesh/hugmesh-be-gateway|repair|$GW
pki-gateway|release.yml|ghcr.io/hugmesh/hugmesh-pki-gateway|repair|$GW
actions|release.yml|ghcr.io/hugmesh/hugmesh-actions|refuse|$PF
federation-api|release.yml|ghcr.io/hugmesh/hugmesh-federation-api|refuse|$PF
forum-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-forum-bff-api|refuse|$PF|$RC
mesh-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-mesh-bff-api|refuse|$PF|$RC
mod-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-mod-bff-api|refuse|$PF|$RC
wiki-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-wiki-bff-api|refuse|$PF|$RC
home-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-home-bff-api|refuse|$RC
owncast-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-owncast-bff-api|refuse|$RC
admin-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-admin-bff-api|refuse|--image-job|build-and-push|$PF|$RC
user-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-user-bff-api|refuse|--image-job|build-and-push|$RC
tube-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-tube-bff-api|refuse|--image-job|build-and-push|$RC
character-forge-bff-api|release.yml|ghcr.io/hugmesh/hugmesh-character-forge-bff-api|refuse|--image-job|build-and-push|$RC
"
# games builds six images from one matrix job; each leg is checked on its own.
for leg in backend:backend:backend/Dockerfile:false frontend:frontend:frontend/Dockerfile:false \
           rpg-builder:rpg-builder:rpg-builder/Dockerfile:true vn-builder:vn-builder:vn-builder/Dockerfile:true \
           wasm-fragment:.:wasm-fragment/Dockerfile:false backend-native:backend:backend/Dockerfile.native:false; do
  IFS=: read -r c ctx df godot <<<"$leg"
  TABLE="$TABLE
games|release.yml|ghcr.io/hugmesh/hugmesh-games/$c|repair|$GAMES_TESTS|--matrix|component=$c|--matrix|context=$ctx|--matrix|dockerfile=$df|--matrix|godot=$godot"
done

# tuwunel's image job reads the per-arch digests from /tmp/digests (its own path);
# the harness writes them there, so the sweep refuses to touch one it did not make.
own_digests=0
if [ -e /tmp/digests ]; then
  echo "FATAL: /tmp/digests exists; the tuwunel row writes there. Move it away and run again."
  exit 2
fi
own_digests=1
held=0; failed=0; broken=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  IFS='|' read -r -a f <<<"$line"
  repo="${f[0]}"; wf="${f[1]}"; image="${f[2]}"; expect="${f[3]}"
  extra=("${f[@]:4}")
  clean=(); for x in "${extra[@]}"; do [ -n "$x" ] && clean+=("$x"); done
  path="$dir/$repo/.github/workflows/$wf"
  label="$repo/$wf${image##*/hugmesh-$repo}"
  if [ ! -f "$path" ]; then
    echo "MISSING $label ($path)"; broken=$((broken + 1)); continue
  fi
  have_image_job=image
  for ((i = 0; i < ${#clean[@]}; i++)); do [ "${clean[$i]}" = --image-job ] && have_image_job="${clean[$((i + 1))]}"; done
  stubs=()
  while IFS= read -r j; do [ -n "$j" ] && stubs+=(--stub-job "$j"); done < <(python3 - "$path" "$have_image_job" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
for j in wf["jobs"]:
    if j not in ("version", "github-release", sys.argv[2]):
        print(j)
PY
)
  prefix=v
  for ((i = 0; i < ${#clean[@]}; i++)); do [ "${clean[$i]}" = --tag-prefix ] && prefix="${clean[$((i + 1))]}"; done
  opts=(); skipnext=0
  for x in "${clean[@]}"; do
    if [ "$skipnext" = 1 ]; then skipnext=0; continue; fi
    if [ "$x" = --tag-prefix ]; then skipnext=1; continue; fi
    opts+=("$x")
  done
  rc=0
  out="$(python3 "$harness" --workflow "$path" --image "$image" --tag-prefix "$prefix" --expect "$expect" "${stubs[@]}" "${opts[@]}" 2>&1)" || rc=$?
  case "$rc" in
    0) echo "ok      $label ($expect): ${out##*$'\n'}"; held=$((held + 1)) ;;
    1) echo "FAILS   $label ($expect):"; printf '%s\n' "$out" | grep -E '^not ok|Release .* was created|created .* over' | sed 's/^/          /' | head -12; failed=$((failed + 1)) ;;
    *) echo "BROKEN  $label: $(printf '%s\n' "$out" | grep -m1 FATAL)"; broken=$((broken + 1)) ;;
  esac
done <<<"$TABLE"
[ "$own_digests" = 1 ] && rm -rf /tmp/digests
echo "== release-rerun-org-sweep: $held held, $failed failed, $broken could not run =="
[ "$failed" = 0 ] && [ "$broken" = 0 ] && exit 0
[ "$failed" != 0 ] && exit 1
exit 2

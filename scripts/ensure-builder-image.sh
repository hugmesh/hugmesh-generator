#!/usr/bin/env bash
# ensure-builder-image.sh — make sure the builder image was built from THIS checkout's recipe.
#
#   ensure-builder-image.sh IMAGE -- BUILD-CMD...   build IMAGE with BUILD-CMD when it is missing,
#                                                   unstamped, or stamped with another recipe
#   ensure-builder-image.sh --hash                  print the current recipe hash (the stamp
#                                                   `make docker-image` puts on the image)
#
# WHY (#854): `make ensure-image` used to build the image only when it was MISSING. An image
# built before a Dockerfile.build change was reused as-is. Measured 2026-10-30: an image from
# 2026-09-24 had no pahole (added to Dockerfile.build on 2026-10-15), and the rpi5 kernel link
# failed hours into a build.
#
# HOW: `make docker-image` stamps the image with the label LABEL below, whose value is a
# sha256 over Dockerfile.build plus every build-context file it COPYs or ADDs (a COPY --from=
# a stage is not a context file and is skipped). This script compares that stamp with the
# checkout's recipe on every run:
#   no such image                -> build
#   no stamp (older/hand-built)  -> rebuild
#   stamp from another recipe    -> rebuild (Docker reuses every unchanged layer, so only the
#                                   layers from the first changed line on are rebuilt)
#   stamp matches                -> nothing, the image is current
#   inspect fails another way    -> build anyway: never reuse an image that could not be
#                                   checked. A daemon that is down then fails the build loudly.
# The stamp does NOT cover build args (CROSSDEV), the base stage3 download, or the Gentoo tree
# an emerge pulls: those change without any checkout change and are outside this check.
#
# BUILDER_CONTEXT (default: the repo root) is the build context the recipe is read from.
set -u

LABEL="org.hugmesh.builder.recipe-sha256"
CONTEXT="${BUILDER_CONTEXT:-$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"
DOCKERFILE="${CONTEXT}/Dockerfile.build"

say() { echo "==> $*"; }
die() { echo "ensure-builder-image: $*" >&2; exit 1; }

_sha256() {   # stdin -> hex digest
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d' ' -f1
  else die "need sha256sum or shasum to hash the builder recipe"; fi
}

# Context-relative sources of every COPY/ADD that reads the build context (no --from=).
# Handles the plain form `COPY [--flag...] SRC... DEST` the Dockerfile uses; a JSON-array
# form or a line continuation is refused loudly rather than silently left out of the hash.
_copy_sources() {
  awk '
    toupper($1) == "COPY" || toupper($1) == "ADD" {
      if ($0 ~ /--from=/) next
      if ($0 ~ /\\[ \t]*$/ || $2 ~ /^\[/) { print "UNSUPPORTED " $0; next }
      n = 0
      for (i = 2; i <= NF; i++) { if ($i ~ /^--/) continue; args[++n] = $i }
      for (i = 1; i < n; i++) print args[i]
      delete args
    }' "${DOCKERFILE}"
}

recipe_hash() {
  [ -f "${DOCKERFILE}" ] || die "no Dockerfile.build in ${CONTEXT}"
  local srcs src f
  srcs="$(_copy_sources)" || die "could not read ${DOCKERFILE}"
  # Check every source BEFORE hashing: a die inside the pipeline below would only end its
  # subshell, and a hash of part of the recipe would be printed as if it were the whole.
  while IFS= read -r src; do
    [ -n "${src}" ] || continue
    case "${src}" in UNSUPPORTED\ *) die "cannot read a COPY/ADD source list: ${src#UNSUPPORTED }";; esac
    [ -e "${CONTEXT}/${src}" ] || die "Dockerfile.build copies '${src}', which is not in ${CONTEXT}"
  done <<< "${srcs}"
  {
    printf 'Dockerfile.build\0'; _sha256 < "${DOCKERFILE}"
    while IFS= read -r src; do
      [ -n "${src}" ] || continue
      while IFS= read -r f; do
        printf '%s\0' "${f#"${CONTEXT}"/}"; _sha256 < "${f}"
      done < <(find "${CONTEXT}/${src}" -type f | LC_ALL=C sort)
    done <<< "${srcs}"
  } | _sha256
}

if [ "${1:-}" = "--hash" ]; then recipe_hash; exit; fi

IMAGE="${1:?usage: ensure-builder-image.sh IMAGE -- BUILD-CMD... | --hash}"
shift
[ "${1:-}" = "--" ] && shift
[ "$#" -gt 0 ] || die "no build command given (usage: ensure-builder-image.sh IMAGE -- BUILD-CMD...)"

want="$(recipe_hash)" || exit 1
err="$(mktemp)"; trap 'rm -f "${err}"' EXIT
have="$(docker image inspect --format "{{ index .Config.Labels \"${LABEL}\" }}" "${IMAGE}" 2>"${err}")"
rc=$?
if [ "${rc}" -ne 0 ]; then
  if grep -qi 'no such image\|no such object' "${err}"; then
    say "builder image '${IMAGE}' missing — building it (first run is LONG)"
  else
    say "could not inspect builder image '${IMAGE}' ($(head -n1 "${err}")) — building it rather than reusing an image that was not checked"
  fi
elif [ "${have}" = "${want}" ]; then
  exit 0
elif [ -z "${have}" ] || [ "${have}" = "<no value>" ]; then
  say "builder image '${IMAGE}' has no recipe stamp (built before this check, or by hand) — rebuilding it from this checkout's Dockerfile.build"
else
  say "builder image '${IMAGE}' was built from another Dockerfile.build (stamp ${have:0:12}, this checkout ${want:0:12}) — rebuilding it; unchanged layers come from the cache"
fi
rm -f "${err}"; trap - EXIT
exec "$@"

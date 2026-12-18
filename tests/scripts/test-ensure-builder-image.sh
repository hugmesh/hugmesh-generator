#!/usr/bin/env bash
# test-ensure-builder-image.sh — `make ensure-image` rebuilds a STALE builder image (#854).
#
# Before #854 ensure-image built the image only when it was missing, so an image built before a
# Dockerfile.build change was reused (measured: an image without pahole broke the rpi5 kernel
# link hours into a build). Now `make docker-image` stamps the image with a hash of the recipe
# and ensure-image compares it on every run. This suite runs the REAL make targets against a
# recording `docker` stub on PATH and pins every case:
#   1. missing image          -> built once, and the build carries the CURRENT recipe stamp
#   2. current stamp          -> nothing is built
#   3. another recipe's stamp -> rebuilt, and the message says why
#   4. no stamp (older image) -> rebuilt
#   5. inspect fails otherwise (daemon down) -> a build is attempted, never a silent reuse,
#      and its failure fails make
#   6. `make -n ensure-image` on a stale image only PRINTS the build (the e2e CLI lane relies
#      on -n being read-only)
#   7. the stamp covers Dockerfile.build AND the context files it COPYs, and nothing else
#   8. a recipe that cannot be hashed stops `make docker-image` instead of building unstamped
#
# OFFLINE. No docker daemon, no image build: `docker` is a stub that records its argv.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
SCRIPT="${REPO}/scripts/ensure-builder-image.sh"
LABEL="org.hugmesh.builder.recipe-sha256"

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }

echo "== ensure-image: missing, current and stale builder images (#854) =="

for t in make bash awk find; do
  command -v "${t}" >/dev/null 2>&1 || { echo "SKIPPED-LOUDLY: ${t} is required and absent — this suite checked NOTHING." >&2; exit 2; }
done
[ -x "${SCRIPT}" ] || { echo "FAIL: ${SCRIPT} is missing or not executable" >&2; exit 1; }

T="$(mktemp -d)"
trap 'rm -rf -- "${T:?}"' EXIT
mkdir -p "${T}/bin" "${T}/state"

# docker stub. State: ${STATE}/label exists = the image exists, its content = the stamp.
# ${STATE}/daemon-down makes every call fail like a stopped daemon. Every call is logged.
cat > "${T}/bin/docker" <<'STUB'
#!/usr/bin/env bash
S="${DOCKER_STUB_STATE:?}"
printf '%s\n' "$*" >> "${S}/calls"
if [ -e "${S}/daemon-down" ]; then
  echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?" >&2
  exit 1
fi
case "$1 $2" in
  "image inspect")
    [ -e "${S}/label" ] || { echo "Error response from daemon: No such image: ${@: -1}" >&2; exit 1; }
    v="$(cat "${S}/label")"; [ -n "${v}" ] && echo "${v}" || echo "<no value>"; exit 0 ;;
  "build -f")
    printf '%s\n' "$*" >> "${S}/builds"
    lbl=""; prev=""
    for a in "$@"; do [ "${prev}" = "--label" ] && lbl="${a}"; prev="${a}"; done
    case "${lbl}" in org.hugmesh.builder.recipe-sha256=*) printf '%s' "${lbl#*=}" > "${S}/label";; *) : > "${S}/label";; esac
    exit 0 ;;
esac
echo "docker stub: unexpected call: $*" >&2; exit 3
STUB
chmod +x "${T}/bin/docker"

S="${T}/state"
reset() { rm -f "${S}/label" "${S}/calls" "${S}/builds" "${S}/daemon-down"; }
builds() { [ -f "${S}/builds" ] && wc -l < "${S}/builds" | tr -d ' ' || echo 0; }
run_make() { (cd "${REPO}" && PATH="${T}/bin:${PATH}" DOCKER_STUB_STATE="${S}" make --no-print-directory "$@" IMAGE=hm-test-builder SRC_SNAPSHOT=0 2>&1); }

WANT="$("${SCRIPT}" --hash)"
[ "${#WANT}" -eq 64 ] && ok "the recipe hash is a sha256 (${WANT:0:12}…)" || bad "the recipe hash is not a sha256: '${WANT}'"

# 1. missing
reset
out="$(run_make ensure-image)"; rc=$?
[ "${rc}" -eq 0 ] && ok "missing: make ensure-image succeeds" || bad "missing: rc=${rc}: ${out}"
[ "$(builds)" = 1 ] && ok "missing: built exactly once" || bad "missing: built $(builds) times"
printf '%s' "${out}" | grep -q "missing — building it" && ok "missing: says it is missing" || bad "missing: no 'missing' line: ${out}"
[ "$(cat "${S}/label" 2>/dev/null)" = "${WANT}" ] && ok "missing: the built image carries the current recipe stamp" \
  || bad "missing: the built image's stamp is '$(cat "${S}/label" 2>/dev/null)', want ${WANT}"

# 2. current
reset; printf '%s' "${WANT}" > "${S}/label"
out="$(run_make ensure-image)"; rc=$?
[ "${rc}" -eq 0 ] && [ "$(builds)" = 0 ] && ok "current: nothing is built" || bad "current: rc=${rc}, built $(builds) times: ${out}"
[ -z "${out}" ] && ok "current: silent" || bad "current: printed: ${out}"

# 3. another recipe's stamp
reset; printf '%s' "0000000000000000000000000000000000000000000000000000000000000000" > "${S}/label"
out="$(run_make ensure-image)"; rc=$?
[ "${rc}" -eq 0 ] && [ "$(builds)" = 1 ] && ok "stale: rebuilt once" || bad "stale: rc=${rc}, built $(builds) times: ${out}"
printf '%s' "${out}" | grep -q "built from another Dockerfile.build" && ok "stale: says it was built from another recipe" || bad "stale: no reason given: ${out}"
[ "$(cat "${S}/label")" = "${WANT}" ] && ok "stale: the rebuilt image carries the current stamp" || bad "stale: stamp after rebuild is '$(cat "${S}/label")'"

# 4. no stamp
reset; : > "${S}/label"
out="$(run_make ensure-image)"; rc=$?
[ "${rc}" -eq 0 ] && [ "$(builds)" = 1 ] && ok "unstamped: rebuilt once" || bad "unstamped: rc=${rc}, built $(builds) times: ${out}"
printf '%s' "${out}" | grep -q "has no recipe stamp" && ok "unstamped: says it has no stamp" || bad "unstamped: no reason given: ${out}"

# 5. inspect fails for another reason
reset; printf '%s' "${WANT}" > "${S}/label"; : > "${S}/daemon-down"
out="$(run_make ensure-image)"; rc=$?
[ "${rc}" -ne 0 ] && ok "daemon down: make ensure-image fails (rc=${rc}), no silent reuse" || bad "daemon down: make ensure-image succeeded: ${out}"
grep -q "^build -f Dockerfile.build" "${S}/calls" && ok "daemon down: a build was attempted, not skipped" || bad "daemon down: no build attempted: $(cat "${S}/calls")"
printf '%s' "${out}" | grep -q "could not inspect builder image" && ok "daemon down: says the image could not be checked" || bad "daemon down: no reason given: ${out}"

# 6. make -n stays read-only
reset; printf '%s' "deadbeef" > "${S}/label"
out="$(run_make -n ensure-image)"; rc=$?
[ "${rc}" -eq 0 ] && ok "make -n: succeeds on a stale image" || bad "make -n: rc=${rc}: ${out}"
[ "$(builds)" = 0 ] && ok "make -n: nothing is built" || bad "make -n: built $(builds) times"
printf '%s' "${out}" | grep -q "docker build -f Dockerfile.build" && ok "make -n: the rebuild is printed" || bad "make -n: no build printed: ${out}"
[ "$(cat "${S}/label")" = "deadbeef" ] && ok "make -n: the image is untouched" || bad "make -n: the image changed"

# 7. what the stamp covers, on a scratch context
C="${T}/ctx"; mkdir -p "${C}/scripts" "${C}/docs"
printf 'FROM scratch AS a\nCOPY --from=a /x /y\nCOPY --chown=0:0 scripts/one.py scripts/two /opt/\nRUN true\n' > "${C}/Dockerfile.build"
echo one > "${C}/scripts/one.py"; mkdir -p "${C}/scripts/two"; echo two > "${C}/scripts/two/f"; echo doc > "${C}/docs/readme"
h() { BUILDER_CONTEXT="${C}" "${SCRIPT}" --hash; }
h0="$(h)"
echo "doc changed" > "${C}/docs/readme"
[ "$(h)" = "${h0}" ] && ok "stamp: a file the recipe does not copy changes nothing" || bad "stamp: an unrelated file changed the stamp"
echo "one changed" > "${C}/scripts/one.py"; h1="$(h)"
[ "${h1}" != "${h0}" ] && ok "stamp: a copied file changes the stamp" || bad "stamp: a copied file did not change the stamp"
echo "two changed" > "${C}/scripts/two/f"; h2="$(h)"
[ "${h2}" != "${h1}" ] && ok "stamp: a file inside a copied directory changes the stamp" || bad "stamp: a copied directory's file did not change the stamp"
echo "# comment" >> "${C}/Dockerfile.build"
[ "$(h)" != "${h2}" ] && ok "stamp: a Dockerfile.build edit changes the stamp" || bad "stamp: a Dockerfile.build edit did not change the stamp"
printf 'COPY missing.txt /x\n' >> "${C}/Dockerfile.build"
out="$(h 2>/dev/null)"; rc=$?
[ "${rc}" -ne 0 ] && [ -z "${out}" ] && ok "stamp: a COPY of a missing file is refused, and no partial hash is printed" \
  || bad "stamp: a COPY of a missing file gave rc=${rc} and printed '${out}'"

# 8. a recipe that cannot be hashed stops `make docker-image` (an unstamped image would be
#    rebuilt on every run)
reset
out="$(BUILDER_CONTEXT="${C}" run_make docker-image)"; rc=$?
[ "${rc}" -ne 0 ] && [ "$(builds)" = 0 ] && ok "docker-image: an unhashable recipe stops the build" \
  || bad "docker-image: rc=${rc}, built $(builds) times: ${out}"

echo
echo "ensure-builder-image: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]

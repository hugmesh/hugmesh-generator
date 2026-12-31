#!/usr/bin/env bash
# test-e2e-media-live-opt-in.sh — test-e2e-func-media-games.sh must leave a running
# mesh alone unless E2E_LIVE_MESH=1. Runs that guard's own credential block in a
# scratch tree, with a local stand-in for the mesh's door and for the seeder.
# Needs bash, curl, git, python3. Touches no mesh, writes no repo file.
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GUARD="${REPO}/tests/scripts/test-e2e-func-media-games.sh"
for t in curl git python3; do command -v "$t" >/dev/null 2>&1 || { echo "SKIPPED-LOUDLY: $t is absent; this suite checked NOTHING" >&2; exit 2; }; done
T="$(mktemp -d)"; DOOR_PID=""
trap '[ -z "${DOOR_PID}" ] || kill "${DOOR_PID}" 2>/dev/null; rm -rf "${T}"' EXIT
trap 'exit 143' INT TERM HUP
P=0; F=0
ok()  { echo "  PASS $1"; P=$((P+1)); }
bad() { echo "  FAIL $1"; F=$((F+1)); }

mkdir -p "${T}/repo/tests/stack"
cp "${REPO}/tests/stack/e2e-password.sh" "${T}/repo/tests/stack/"
cat > "${T}/repo/tests/stack/seed-e2e.sh" <<'S'
echo seeded >> "${SEED_LOG}"
( umask 077; echo "E2E_PASSWORD=from-the-seeder-0123456789" > "${E2E_CREDENTIALS_FILE}" )
S
sed -n '/^# >>> credential-resolution/,/^# <<< credential-resolution/p' "${GUARD}" > "${T}/block.sh"
if grep -q 'SEED_CASDOOR_ONLY=1' "${T}/block.sh" && grep -q '^# <<<' "${T}/block.sh"; then ok "the guard's credential block was found"
else bad "the guard's credential block was not found: nothing below would mean anything"; exit 1; fi

# The stand-in door: answers 200 and records each request.
python3 - "${T}" <<'PY' &
import http.server, sys
d = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(d + '/hits', 'a').write('hit\n'); self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
s = http.server.HTTPServer(('127.0.0.1', 0), H)
open(d + '/port.tmp', 'w').write(str(s.server_port))
import os; os.rename(d + '/port.tmp', d + '/port'); s.serve_forever()
PY
DOOR_PID=$!
for _ in $(seq 50); do [ -s "${T}/port" ] && break; sleep 0.1; done
[ -s "${T}/port" ] || { bad "the stand-in door did not start"; exit 1; }
DOOR="http://127.0.0.1:$(cat "${T}/port")"

# run_block [VAR=value...]: sets R to "provenance|docker address|page address|hits|seeds|password kind".
run_block() {
  rm -rf "${T}/work"; mkdir -p "${T}/work"; : > "${T}/hits"; : > "${T}/seeds"
  R="$(env -u E2E_PASSWORD -u E2E_CREDENTIALS_FILE -u E2E_LIVE_MESH -u E2E_SELF_SEED \
      SNAP_BASE_URL="${DOOR}" SNAP_ENV_DOCKER_BASE_URL="${DOOR}" SEED_LOG="${T}/seeds" \
      B="${T}/block.sh" REPO="${T}/repo" WORK="${T}/work" "$@" bash -c '
    set -u; info() { :; }; fail() { echo "FAIL $1" >&2; }
    . "$B" >/dev/null
    case "$E2E_PASSWORD" in exported-*) k=exported ;; saved-*) k=saved ;; from-the-seeder-*) k=seeder ;; *) k=run-local ;; esac
    printf "%s|%s|%s|%s" "$E2E_CREDENTIAL_PROVENANCE" "$SNAP_ENV_DOCKER_BASE_URL" "$SNAP_BASE_URL" "$k"' 2>"${T}/err")"
  R="${R}|$(grep -c . "${T}/hits")|$(grep -c . "${T}/seeds")"
}
want() { if [ "${R}" = "$2" ]; then ok "$1"; else bad "$1: got '${R}', want '$2'"; sed 's/^/       /' "${T}/err"; fi; }
PIN="http://127.0.0.1:1/no-running-mesh-is-used"
OFF="generated|${PIN}|${PIN}|run-local|0|0"
SAVED="${T}/repo/.e2e-credentials"

run_block;                                     want "door up, no password: no request, no accounts" "${OFF}"
run_block E2E_PASSWORD=exported-0123456789;    want "door up, exported password: not used" "${OFF}"
run_block E2E_LIVE_MESH=yes;                   want "only the exact value 1 turns it on" "${OFF}"
( umask 077; echo "E2E_PASSWORD=saved-0123456789abcdef" > "${SAVED}" ); before="$(cksum < "${SAVED}")"
run_block;                                     want "door up, saved password: not used" "${OFF}"
run_block E2E_LIVE_MESH=1;                     want "switched on, saved password: used, no accounts made" "file|${DOOR}|${DOOR}|saved|0|0"
[ "$(cksum < "${SAVED}")" = "${before}" ] && ok "the saved password file is unchanged" || bad "the saved password file changed"
rm -f "${SAVED}"
run_block E2E_LIVE_MESH=1 E2E_PASSWORD=exported-0123456789; want "switched on, exported password: used" "env|${DOOR}|${DOOR}|exported|0|0"
run_block E2E_LIVE_MESH=1 E2E_SELF_SEED=0;     want "switched on, E2E_SELF_SEED=0: no accounts" "${OFF}"
run_block E2E_LIVE_MESH=1;                     want "switched on, no password: accounts are made once" "seeded|${DOOR}|${DOOR}|seeder|1|1"
echo "== media/games live opt-in: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

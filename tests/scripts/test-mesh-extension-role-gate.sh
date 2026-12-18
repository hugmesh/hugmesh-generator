#!/usr/bin/env bash
# test-mesh-extension-role-gate.sh — only a verified Casdoor admin or superadmin may start
# a mesh-extension node (clients/docker-mesh-extension/lib/role_gate.py).
#
# OFFLINE: python3 + OpenSSL. Real RS256 tokens are minted and signed per case
# (tests/scripts/mesh_extension_role_gate_cases.py); then four mutated copies of the gate
# must each fail at least one case.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
GATE="${REPO}/clients/docker-mesh-extension/lib/role_gate.py"
CASES="${HERE}/mesh_extension_role_gate_cases.py"
for t in python3 openssl; do
  command -v "$t" >/dev/null 2>&1 || { echo "  FAIL ${t} is required (refusing to skip: a skipping gate never guards)"; exit 2; }
done
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

echo "== mesh-extension role gate =="
out="$(python3 "${CASES}" "${GATE}" "${WORK}" 2>&1)"
printf '%s\n' "${out}"
P=$((P + $(grep -c '^  PASS ' <<<"${out}"))); F=$((F + $(grep -c '^  FAIL ' <<<"${out}")))
[ "$(grep -c '^  PASS ' <<<"${out}")" -ge 20 ] || bad "fewer than 20 cases ran: the harness did not run them all"

echo "-- negative controls --"
control() { # <label> <old> <new>
  local label="$1" m="${WORK}/gate-${1}.py"
  python3 - "${GATE}" "${m}" "$2" "$3" <<'PY' || { bad "CONTROL ${label}: anchor not found (the control proves nothing)"; return; }
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src, encoding="utf-8").read()
if old not in s: sys.exit(1)
open(dst, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
  local reds; reds="$(python3 "${CASES}" "${m}" "${WORK}" 2>&1 | grep -c '^  FAIL ')"
  [ "${reds}" -gt 0 ] && ok "CONTROL ${label}: caught (${reds} red)" || bad "CONTROL ${label}: SURVIVED"
}
control no-signature-check 'if not any(rsa_verify(k, signing_input, sig) for k in keys):' 'if False:'
control any-algorithm 'header.get("alg") != "RS256"' 'False'
control no-expiry 'now > exp + SKEW' 'False'
control any-role '        if want in held:' '        if True:'

echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]

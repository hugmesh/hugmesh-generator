#!/usr/bin/env bash
# test-mesh-extension-options.sh — the options a mesh-extension token carries: edge AI
# (Ollama), the GPU and its throttle, resource limits, and the desktop owner's limits
# that can only lower them (clients/docker-mesh-extension/lib/extension_options.py).
#
# OFFLINE: python3. Cases in tests/scripts/mesh_extension_options_cases.py; then four
# mutated copies must each fail at least one case.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
MOD="${REPO}/clients/docker-mesh-extension/lib/extension_options.py"
CASES="${HERE}/mesh_extension_options_cases.py"
command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 is required (refusing to skip)"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

echo "== mesh-extension token options =="
out="$(python3 "${CASES}" "${MOD}" "${WORK}" 2>&1)"
printf '%s\n' "${out}"
P=$((P + $(grep -c '^  PASS ' <<<"${out}"))); F=$((F + $(grep -c '^  FAIL ' <<<"${out}")))
[ "$(grep -c '^  PASS ' <<<"${out}")" -ge 35 ] || bad "fewer than 35 cases ran: the harness did not run them all"

echo "-- negative controls --"
control() {
  local label="$1" m="${WORK}/opt-${1}.py"
  python3 - "${MOD}" "${m}" "$2" "$3" <<'PY' || { bad "CONTROL ${label}: anchor not found (the control proves nothing)"; return; }
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src, encoding="utf-8").read()
if old not in s: sys.exit(1)
open(dst, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
  local reds; reds="$(python3 "${CASES}" "${m}" "${WORK}" 2>&1 | grep -c '^  FAIL ')"
  [ "${reds}" -gt 0 ] && ok "CONTROL ${label}: caught (${reds} red)" || bad "CONTROL ${label}: SURVIVED"
}
control desktop-raises-cpu 'str(min(float(lim["cpus"]), float(c)))' 'str(max(float(lim["cpus"]), float(c)))'
control ai-without-gpu '        if dev == "none":
            raise OptionError("edge AI needs a GPU' '        if False:
            raise OptionError("edge AI needs a GPU'
control no-taint 'TAINT = "hugmesh.net/extension=true:NoSchedule"' 'TAINT = ""'
control gpu-off-ignored '    if g is not None and g in OFF:' '    if False:'

echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]

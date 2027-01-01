#!/usr/bin/env bash
# kind-login-remote.sh: where the cluster lane's pages load the sign-in part from (app setting
# shell.login_remote; the Studio GUI, its text version and --app-settings edit the same one).
#
#   bash scripts/kind-login-remote.sh status        what is set
#   bash scripts/kind-login-remote.sh sync          follow the domains' own settings
#   bash scripts/kind-login-remote.sh set ADDRESS   /path/remoteEntry.json, or an https address on
#                                                   the page's own host or a name below it
#   bash scripts/kind-login-remote.sh reset         back to /login/remoteEntry.json
#
# Writes the ConfigMap shell-settings (ns hugmesh-frontend) and restarts the shell to pick it up.
# Set KIND_CONTEXT to use it on another cluster.
set -uo pipefail
CTX="${KIND_CONTEXT:-kind-hugmesh-local}"; NS=hugmesh-frontend
K() { kubectl --context "${CTX}" -n "${NS}" "$@"; }
fail() { echo "FAIL: $1" >&2; exit "${2:-1}"; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; PY="${PYTHON:-python3}"
LOOKS="${KIND_LOOKS_DIR:-${ROOT}/tests/stack/.looks}"
case "${1:-status}" in
  status)
    cur="$(K get configmap shell-settings -o jsonpath='{.data.login-remote}' 2>/dev/null)"
    echo "sign-in part: ${cur:-/login/remoteEntry.json (the usual one)}"
    exit 0 ;;
  sync)
    [ -f "${LOOKS}/domains.json" ] || fail "no domains.json under ${LOOKS} (set KIND_LOOKS_DIR)" 2
    out="$(cd "${ROOT}/studio" && "${PY}" -m hugmesh_studio.core.app_attributes kind-shell "${LOOKS}/domains.json")" \
      || fail "could not read the domain settings"
    eval "${out}"; want="${KS_LOGIN_REMOTE:-}" ;;
  set) want="${2:-}"; [ -n "${want}" ] || fail "usage: $0 set ADDRESS" 2 ;;
  reset) want="" ;;
  *) fail "usage: $0 status | sync | set ADDRESS | reset" 2 ;;
esac
if [ -n "${want}" ]; then
  (cd "${ROOT}/studio" && "${PY}" -c 'import sys
from hugmesh_studio.core import app_attributes as a
why = a.problems("shell", {"login_remote": sys.argv[1]})
sys.exit("; ".join(why) if why else 0)' "${want}") || fail "'${want}' is not a sign-in part address" 2
fi
K create configmap shell-settings --from-literal="login-remote=${want}" --dry-run=client -o yaml \
  | K apply -f - >/dev/null || fail "could not write ConfigMap shell-settings"
K rollout restart deploy/hugmesh-host-shell >/dev/null || fail "could not restart the shell"
K rollout status deploy/hugmesh-host-shell --timeout=180s | tail -1
[ "${PIPESTATUS[0]}" -eq 0 ] || fail "the shell did not come back in time"
echo "==> sign-in part: ${want:-/login/remoteEntry.json (the usual one)}"

#!/usr/bin/env bash
# hugmesh-node-report-token (hugmesh-generator#748): the per-device narrow report credential.
# curl and jq are real; curl is a stub on PATH that records its argv and its -K config.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "${HERE}/../.." && pwd)"
SCRIPT="${REPO}/specs/usr/sbin/hugmesh-node-report-token"
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  PASS $*"; }
bad() { fail=$((fail+1)); echo "  FAIL $*"; }
W="$(mktemp -d "${TMPDIR:-/tmp}/nrt.XXXXXX")"; trap 'rm -rf "${W}"' EXIT
mkdir -p "${W}/root/etc/hugmesh/registry" "${W}/bin"
cat > "${W}/bin/curl" <<'S'
#!/usr/bin/env bash
echo "$@" > "${NRT_ARGV}"
while [ $# -gt 0 ]; do [ "$1" = "-K" ] && cp "$2" "${NRT_CFG}"; shift; done
if [ "${NRT_FAIL:-0}" = 1 ]; then exit 22; fi
printf '%s' "${NRT_REPLY:-{\"access_token\":\"tok-abc\",\"token_type\":\"Bearer\"}}"
S
chmod +x "${W}/bin/curl"
export PATH="${W}/bin:${PATH}" NRT_ARGV="${W}/argv" NRT_CFG="${W}/cfg" HUGMESH_NODE_ROOT="${W}/root"
ENV="${W}/root/etc/hugmesh/registry/node.env"; SEC="${W}/root/etc/hugmesh/registry/node-report-secret"
run() { bash "${SCRIPT}" 2>/dev/null; }

: > "${ENV}"
out="$(run)"; rc=$?; [ "${rc}" = 1 ] && [ -z "${out}" ] && ok "unconfigured node: exit 1, no output" || bad "unconfigured: rc=${rc} out=${out}"
printf 'NODE_REPORT_TOKEN_URL=https://idp.example/api/login/oauth/access_token\nNODE_REPORT_CLIENT_ID=dev-123\n' > "${ENV}"
out="$(run)"; rc=$?; [ "${rc}" = 1 ] && [ -z "${out}" ] && ok "no secret file: exit 1" || bad "no secret: rc=${rc}"
printf 'sup3rs3cret\n' > "${SEC}"; chmod 600 "${SEC}"
out="$(run)"; rc=$?
[ "${rc}" = 0 ] && [ "${out}" = "tok-abc" ] && ok "configured: prints the access token" || bad "configured: rc=${rc} out=${out}"
grep -q 'sup3rs3cret' "${NRT_ARGV}" && bad "the secret is on curl's argv" || ok "the secret never reaches curl's argv"
grep -q 'client_secret=sup3rs3cret' "${NRT_CFG}" && grep -q 'grant_type=client_credentials' "${NRT_CFG}" && grep -q 'client_id=dev-123' "${NRT_CFG}" \
    && ok "request is a client_credentials grant for this device's client id" || bad "request body wrong"
NRT_FAIL=1 out="$(NRT_FAIL=1 run)"; rc=$?; [ "${rc}" = 1 ] && [ -z "${out}" ] && ok "IdP error: exit 1, nothing printed" || bad "IdP error: rc=${rc}"
out="$(NRT_REPLY='{"error":"invalid_client"}' run)"; rc=$?; [ "${rc}" = 1 ] && [ -z "${out}" ] && ok "reply without access_token: exit 1" || bad "no token: rc=${rc}"
printf 'NODE_REPORT_TOKEN_URL=https://idp.example/t\nNODE_REPORT_CLIENT_ID=dev-123\nNODE_REPORT_CLIENT_SECRET_FILE=/etc/hugmesh/registry/other\n' > "${ENV}"
printf 'othersecret\n' > "${W}/root/etc/hugmesh/registry/other"
run >/dev/null; grep -q 'client_secret=othersecret' "${NRT_CFG}" && ok "NODE_REPORT_CLIENT_SECRET_FILE overrides the default path" || bad "secret file override ignored"
# The private temp dir holds the client secret in the curl config: it must be gone after a
# run (the reporters call this every minute from cron), and the run must leave no error on
# stderr (an EXIT trap reading a local that is already out of scope fails under set -u).
T2="${W}/tmp"; mkdir -p "${T2}"; printf 'sup3rs3cret\n' > "${SEC}"; chmod 600 "${SEC}"
printf 'NODE_REPORT_TOKEN_URL=https://idp.example/t\nNODE_REPORT_CLIENT_ID=dev-123\n' > "${ENV}"
err="$(TMPDIR="${T2}" bash "${SCRIPT}" 2>&1 >/dev/null)"; rc=$?
[ "${rc}" = 0 ] && [ -z "$(ls -A "${T2}")" ] && ok "the temp dir holding the secret is removed after a run" \
    || bad "temp dir left behind after a run (rc=${rc}): $(ls -A "${T2}" | tr '\n' ' ')"
[ -z "${err}" ] && ok "a successful run writes nothing to stderr" || bad "stderr after a run: ${err}"
echo; echo "== RESULT: ${pass} passed, ${fail} failed =="
[ "${fail}" -eq 0 ] || exit 1

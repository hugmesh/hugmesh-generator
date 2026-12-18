#!/usr/bin/env bash
# test-node-report-credential.sh — pins the per-device node report client
# (hugmesh-generator#748, option A):
#
#   gen-provision-keys.sh mints, with every key stick,
#     KEYS/node-report/client_id      node-report-<device id>
#     KEYS/node-report/client_secret  0600
#     KEYS/node-report/token_url      https://id.<CLUSTER_DOMAIN>/api/login/oauth/access_token
#     vault-seed/device/<id>/node-report/client_secret   0600, Vault only
#   and ingest.json names the client (node_report_client_id); the secret is never
#   printed, and a re-run does not trip the foreign-escrow guard on its own file.
#
#   provision.sh's provision_node_report_credential installs the secret at
#   /etc/hugmesh/registry/node-report-secret 0600, upserts the three NODE_REPORT_*
#   keys in node.env (keeping every other line), refuses a malformed client id,
#   drops a non-https token URL, never logs the secret, and is called from main().
#
# The node.env keys are the ones specs/usr/sbin/hugmesh-node-report-token reads.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GPK="${REPO}/scripts/gen-provision-keys.sh"
PV="${REPO}/specs/etc/keys-provision/provision.sh"
TOK="${REPO}/specs/usr/sbin/hugmesh-node-report-token"
[ -f "${GPK}" ] || { echo "  FAIL gen-provision-keys.sh missing"; exit 1; }
[ -f "${PV}" ]  || { echo "  FAIL provision.sh missing"; exit 1; }
. "$(dirname "${BASH_SOURCE[0]}")/../lib/guard-preflight.sh"
# Transitive tool set: gen-provision-keys.sh needs openssl, ssh-keygen, python3,
# and its keystore step needs keytool.
guard_require_tools openssl python3 jq ssh-keygen keytool

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
SCR="$(mktemp -d)"
trap 'rm -rf "${SCR}"' EXIT
strip_comments() { sed -e 's/^[[:space:]]*#.*$//' -e 's/[[:space:]]#.*$//' "$1"; }

echo "== gen-provision-keys.sh mints the node report client (#748) =="
OUT="${SCR}/bundle"
LOG="${SCR}/gpk.log"
if ! CLUSTER_DOMAIN=mesh.example.test NONINTERACTIVE=1 RANDOM_PW=true timeout 120 \
        "${GPK}" -r pki -o "${OUT}" --admin testadmin >"${LOG}" 2>&1; then
    bad "gen-provision-keys.sh -r pki failed"; tail -20 "${LOG}"
else
    NR="${OUT}/node-report"
    cid="$(cat "${NR}/client_id" 2>/dev/null)"
    if [[ "${cid}" =~ ^node-report-[a-z0-9-]+$ ]]; then
        ok "client_id is node-report-<device id> (${cid})"
    else
        bad "client_id is '${cid}'"
    fi
    dev="${cid#node-report-}"
    VS="${OUT}/vault-seed/device/${dev}/node-report/client_secret"
    [ "$(stat -c '%a' "${NR}/client_secret" 2>/dev/null)" = 600 ] \
        && ok "stick secret is 0600" || bad "stick secret mode $(stat -c '%a' "${NR}/client_secret" 2>/dev/null || echo missing)"
    [ "$(stat -c '%a' "${VS}" 2>/dev/null)" = 600 ] \
        && ok "Vault seed copy is 0600" || bad "Vault seed copy mode $(stat -c '%a' "${VS}" 2>/dev/null || echo missing)"
    sec="$(cat "${NR}/client_secret" 2>/dev/null)"
    if [[ "${sec}" =~ ^[0-9a-f]{64}$ ]] && cmp -s "${NR}/client_secret" "${VS}"; then
        ok "secret is 32 random bytes in hex, the same on the stick and in the Vault seed"
    else
        bad "secret shape or copies differ"
    fi
    [ "$(cat "${NR}/token_url" 2>/dev/null)" = "https://id.mesh.example.test/api/login/oauth/access_token" ] \
        && ok "token_url is the mesh's own Casdoor issuer" || bad "token_url is '$(cat "${NR}/token_url" 2>/dev/null)'"
    ING="${OUT}/vault-seed/device/${dev}/ingest.json"
    [ "$(jq -r '.node_report_client_id // empty' "${ING}" 2>/dev/null)" = "${cid}" ] \
        && ok "ingest.json names the report client" || bad "ingest.json lacks node_report_client_id"
    if [ -n "${sec}" ] && grep -qF "${sec}" "${LOG}"; then
        bad "the secret was printed"
    else
        ok "the secret is never printed"
    fi
    if [ -n "${sec}" ] && grep -qF "${sec}" "${ING}"; then
        bad "ingest.json carries the secret"
    else
        ok "ingest.json carries no secret"
    fi
    # A second run over the same output must accept its own escrow file (the
    # foreign-escrow guard lists exactly what this script writes).
    if CLUSTER_DOMAIN=mesh.example.test NONINTERACTIVE=1 RANDOM_PW=true timeout 120 \
            "${GPK}" -r pki -o "${OUT}" --admin testadmin >"${LOG}.2" 2>&1; then
        ok "a re-run over the same bundle passes the escrow guard"
    else
        if grep -q "node-report" "${LOG}.2"; then
            bad "the escrow guard refused the node-report secret"; tail -20 "${LOG}.2"
        else
            bad "re-run failed for another reason"; tail -20 "${LOG}.2"
        fi
    fi
    # Without a CLUSTER_DOMAIN the URL stays empty (the node keeps its legacy credential).
    OUT2="${SCR}/bundle-nodomain"
    if env -u CLUSTER_DOMAIN NONINTERACTIVE=1 RANDOM_PW=true timeout 120 \
            "${GPK}" -r pki -o "${OUT2}" --admin testadmin >"${LOG}.3" 2>&1; then
        [ -f "${OUT2}/node-report/token_url" ] && [ -z "$(tr -d '[:space:]' < "${OUT2}/node-report/token_url")" ] \
            && ok "no CLUSTER_DOMAIN -> empty token_url" || bad "token_url without a domain: '$(cat "${OUT2}/node-report/token_url" 2>/dev/null)'"
    else
        bad "gen-provision-keys.sh without CLUSTER_DOMAIN failed"; tail -20 "${LOG}.3"
    fi
fi

echo "== provision.sh installs it (#748) =="
fn="$(sed -n '/^provision_node_report_credential()/,/^}/p' "${PV}")"
if [ -z "${fn}" ]; then
    bad "provision_node_report_credential missing"
else
    grep -q 'provision_node_report_credential' <<< "$(strip_comments "${PV}" | sed -n '/^main()/,$p')" \
        && ok "called from main()" || bad "not called from main()"
    T="${SCR}/root"
    body="$(printf '%s\n' "${fn}" | sed "s|reg_dir=/etc/hugmesh/registry|reg_dir=${T}/registry|")"
    run_prov() {  # $1 = KEYS dir
        BASE="$1" bash -c "log(){ echo \"L \$*\"; }; warn(){ echo \"W \$*\"; }; chown(){ :; }
            ${body}
            provision_node_report_credential" 2>&1
    }
    K="${SCR}/keys"; mkdir -p "${K}/node-report" "${T}/registry"
    printf 'node-report-dev-abc123\n' > "${K}/node-report/client_id"
    printf 'deadbeefcafe0123456789\n' > "${K}/node-report/client_secret"
    printf 'https://id.mesh.example.test/api/login/oauth/access_token\n' > "${K}/node-report/token_url"
    printf 'REGISTRY_BFF_URL=https://bff.example.test\nNODE_REPORT_CLIENT_ID=stale\n' > "${T}/registry/node.env"
    out="$(run_prov "${K}")"
    S="${T}/registry/node-report-secret"
    [ "$(stat -c '%a' "${S}" 2>/dev/null)" = 600 ] && cmp -s "${S}" "${K}/node-report/client_secret" \
        && ok "secret installed 0600" || bad "secret not installed 0600: ${out}"
    E="${T}/registry/node.env"
    grep -qx 'REGISTRY_BFF_URL=https://bff.example.test' "${E}" && ok "node.env keeps its other lines" || bad "node.env lost a line"
    [ "$(grep -c '^NODE_REPORT_CLIENT_ID=' "${E}")" = 1 ] && grep -qx 'NODE_REPORT_CLIENT_ID=node-report-dev-abc123' "${E}" \
        && ok "node.env NODE_REPORT_CLIENT_ID replaced, once" || bad "NODE_REPORT_CLIENT_ID: $(grep '^NODE_REPORT_CLIENT_ID=' "${E}")"
    grep -qx 'NODE_REPORT_TOKEN_URL=https://id.mesh.example.test/api/login/oauth/access_token' "${E}" \
        && grep -qx "NODE_REPORT_CLIENT_SECRET_FILE=${S}" "${E}" \
        && ok "node.env names the token URL and the secret file" || bad "node.env: $(cat "${E}")"
    grep -q 'deadbeefcafe' <<< "${out}" && bad "provision logged the secret" || ok "provision never logs the secret"
    # The token helper reads exactly these keys.
    for k in NODE_REPORT_TOKEN_URL NODE_REPORT_CLIENT_ID NODE_REPORT_CLIENT_SECRET_FILE; do
        grep -q "${k}" "${TOK}" || bad "hugmesh-node-report-token does not read ${k}"
    done
    ok "hugmesh-node-report-token reads the three keys provision writes"
    # Idempotent: a second run leaves one copy of each key.
    run_prov "${K}" >/dev/null
    [ "$(grep -c '^NODE_REPORT_' "${E}")" = 3 ] && ok "a second run keeps one line per key" || bad "after re-run: $(grep '^NODE_REPORT_' "${E}")"
    # Refusals.
    rm -rf "${T}/registry"; mkdir -p "${T}/registry"
    printf 'evil; rm -rf /\n' > "${K}/node-report/client_id"
    out="$(run_prov "${K}")"
    [ ! -e "${S}" ] && grep -q '^W .*malformed' <<< "${out}" && ok "a malformed client id is refused" || bad "malformed client id accepted: ${out}"
    printf 'node-report-dev-abc123\n' > "${K}/node-report/client_id"
    printf 'http://id.mesh.example.test/x\n' > "${K}/node-report/token_url"
    out="$(run_prov "${K}")"
    grep -qx 'NODE_REPORT_TOKEN_URL=' "${T}/registry/node.env" && grep -q '^W .*https' <<< "${out}" \
        && ok "a non-https token URL is dropped" || bad "non-https URL kept: $(cat "${T}/registry/node.env")"
    rm -rf "${T}/registry" "${K}/node-report"
    out="$(run_prov "${K}")"
    [ ! -e "${T}/registry/node.env" ] && grep -q 'absent' <<< "${out}" \
        && ok "no KEYS/node-report -> nothing installed, node.env untouched" || bad "absent dir: ${out}"
fi

echo "node-report-credential: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ] || exit 1

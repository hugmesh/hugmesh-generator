#!/usr/bin/env bash
# test-keystores-ed25519.sh — KEY_TYPE=ed25519 in scripts/gen-keystores.sh makes an
# Ed25519 cluster CA and Ed25519 service identities that a JVM accepts for
# service-to-service mTLS (hugmesh-generator#1177).
#
# What it checks:
#   1. gen-keystores.sh with KEY_TYPE=ed25519 exits 0, and its log names the Ed25519
#      signature (not a digest Ed25519 does not use).
#   2. The CA and every service leaf are Ed25519 keys; each leaf chains to the CA and
#      carries keyUsage digitalSignature only (an Ed25519 key cannot encipher or
#      agree keys), with serverAuth and clientAuth.
#   3. A real TLS 1.3 handshake in the JVM (tests/keystores/MtlsHandshake.java), with
#      the server requiring a client certificate: two of the generated JKS identities
#      and the generated truststore complete it, and both peers present Ed25519 keys.
#   4. The same server refuses a client that offers no certificate (the check is
#      not vacuous).
#   5. An unknown KEY_TYPE still fails with a message that names ed25519.
#
# Rootless; needs openssl + keytool + java + python3.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
GEN="${REPO}/scripts/gen-keystores.sh"
BRAND="${BRAND:-hugmesh}"

. "${HERE}/../lib/guard-preflight.sh"
guard_require_tools openssl keytool java python3

W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT
P=0; F=0
ok(){ echo "  PASS $*"; P=$((P+1)); }
bad(){ echo "  FAIL $*"; F=$((F+1)); }
pw(){ python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["services"][sys.argv[2]] if len(sys.argv)>2 else d["truststore"])' "$1" "${@:2}"; }

echo "== gen-keystores KEY_TYPE=ed25519 =="

# ── 1) generate ──────────────────────────────────────────────────────
OUT="${W}/out"
LOG="$(KEY_TYPE=ed25519 bash "${GEN}" "${OUT}" 2>&1)"; rc=$?
[ "${rc}" -eq 0 ] && ok "generator exits 0 with KEY_TYPE=ed25519" || bad "generator failed (rc=${rc}): ${LOG}"
echo "${LOG}" | grep "Generating cluster CA (ED25519, Ed25519 signature)" >/dev/null \
  && ok "the CA log line names the Ed25519 signature" || bad "CA log line: $(echo "${LOG}" | grep 'cluster CA')"

CA="${OUT}/certs/cluster-ca.crt"
KS="${OUT}/keystores"
PWJ="${KS}/passwords.json"

# ── 2) keys, chain, usages ───────────────────────────────────────────
if openssl x509 -in "${CA}" -noout -text 2>/dev/null | grep "Public Key Algorithm: ED25519" >/dev/null; then
  ok "cluster CA is an Ed25519 key"
else
  bad "cluster CA is not Ed25519: $(openssl x509 -in "${CA}" -noout -text 2>/dev/null | grep 'Public Key Algorithm')"
fi

SERVICES=("${BRAND}-pki-gateway" "${BRAND}-be-gateway" "${BRAND}-admin-bff-api")
for svc in "${SERVICES[@]}"; do
  jks="${KS}/${svc}.keystore.jks"
  pass="$(pw "${PWJ}" "${svc}")"
  pem="${W}/${svc}.pem"
  keytool -exportcert -rfc -alias "${svc}" -keystore "${jks}" -storepass "${pass}" > "${pem}" 2>/dev/null
  txt="$(openssl x509 -in "${pem}" -noout -text 2>/dev/null)"
  echo "${txt}" | grep "Public Key Algorithm: ED25519" >/dev/null && ok "${svc}: leaf is Ed25519" || bad "${svc}: leaf is not Ed25519"
  openssl verify -CAfile "${CA}" "${pem}" >/dev/null 2>&1 && ok "${svc}: chains to the cluster CA" || bad "${svc}: does not chain to the CA"
  ku="$(echo "${txt}" | grep -A1 'X509v3 Key Usage' | tail -1 | tr -d ' ')"
  [ "${ku}" = "DigitalSignature" ] && ok "${svc}: keyUsage is digitalSignature only" || bad "${svc}: keyUsage is '${ku}'"
  echo "${txt}" | grep -A1 'Extended Key Usage' | tail -1 | grep "TLS Web Server Authentication, TLS Web Client Authentication" >/dev/null \
    && ok "${svc}: serverAuth and clientAuth" || bad "${svc}: extendedKeyUsage is wrong"
done

# ── 3) a real mTLS handshake in the JVM ──────────────────────────────
TS="${KS}/truststore.jks"; TSP="$(pw "${PWJ}")"
S="${BRAND}-pki-gateway"; C="${BRAND}-admin-bff-api"
RES="$(java "${HERE}/MtlsHandshake.java" "${TS}" "${TSP}" \
        "${KS}/${S}.keystore.jks" "$(pw "${PWJ}" "${S}")" \
        "${KS}/${C}.keystore.jks" "$(pw "${PWJ}" "${C}")" 2>&1 | grep -E '^(OK|FAIL)' )"
case "${RES}" in
  "OK TLSv1.3 "*" server=EdDSA client=EdDSA"|"OK TLSv1.3 "*" server=Ed25519 client=Ed25519")
    ok "JVM mTLS handshake with Ed25519 identities: ${RES#OK }" ;;
  *) bad "JVM mTLS handshake: ${RES:-no output}" ;;
esac

# ── 4) …and the server refuses a client with no certificate ──────────
RES="$(java "${HERE}/MtlsHandshake.java" "${TS}" "${TSP}" \
        "${KS}/${S}.keystore.jks" "$(pw "${PWJ}" "${S}")" - - 2>&1 | grep -E '^(OK|FAIL)' )"
case "${RES}" in
  FAIL*) ok "a client with no certificate is refused" ;;
  *)     bad "a client with no certificate was let in: ${RES:-no output}" ;;
esac

# ── 5) an unknown family still fails, naming the accepted ones ───────
LOG="$(KEY_TYPE=dsa bash "${GEN}" "${W}/bad" 2>&1)"; rc=$?
if [ "${rc}" -ne 0 ] && echo "${LOG}" | grep "use rsa|ec|ed25519" >/dev/null; then
  ok "KEY_TYPE=dsa is refused and the message names rsa|ec|ed25519"
else
  bad "KEY_TYPE=dsa: rc=${rc}: $(echo "${LOG}" | tail -2)"
fi

echo "RESULT: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]

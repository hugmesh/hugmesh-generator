#!/usr/bin/env bash
# test-keystores-external-ca.sh — integration test for the EXTERNAL-CA mode of
# scripts/gen-keystores.sh. Verifies that when an existing CA (CA_CERT + CA_KEY)
# is provided, every generated leaf is signed by THAT CA (chains to it, issuer =
# its CN), the truststore bundles it, the provided CA is never overwritten, the
# CA private key is never written into the output dir or printed, and that the
# negative paths (cert/key mismatch, only one of the pair) fail cleanly.
#
# Rootless; needs openssl + keytool + python3. (kubeadm seeding is exercised by
# gen-provision-keys.sh, not here.)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GEN="${REPO}/scripts/gen-keystores.sh"
BRAND="${BRAND:-hugmesh}"
# Mirror scripts/gen-keystores.sh SERVICES (the Java machine-users that get an
# mTLS identity keystore).
EXPECT=("${BRAND}-pki-gateway" "${BRAND}-be-gateway" "${BRAND}-fe-gateway"
        "${BRAND}-api" "${BRAND}-admin-bff-api" "${BRAND}-mod-bff-api" "${BRAND}-user-bff-api")

# Tool preflight is FAIL-CLOSED (tests/lib/guard-preflight.sh): a missing tool
# makes this guard exit 1, never 0. The old `SKIP … exit 0` shape turned an
# under-provisioned CI image into a green check. Deliberate local opt-out:
# GUARD_TOOLING_ALLOW_SKIP=1 — a name .gitlab-ci.yml is forbidden to contain.
. "$(dirname "${BASH_SOURCE[0]}")/../lib/guard-preflight.sh"
guard_require_tools openssl keytool python3

W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT
P=0; F=0
ok(){ echo "  PASS $*"; P=$((P+1)); }
bad(){ echo "  FAIL $*"; F=$((F+1)); }
pw(){ python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["services"][sys.argv[2]] if len(sys.argv)>2 else d["truststore"])' "$1" "${@:2}"; }

echo "== gen-keystores EXTERNAL-CA integration test =="

# ── Throwaway external root CA with a DISTINCT CN ──────────────────
CADIR="${W}/ext-ca"; mkdir -p "${CADIR}"
CA_CN="External Test Root CA"
openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
  -keyout "${CADIR}/root.key" -out "${CADIR}/root.crt" \
  -subj "/O=ExtTest/CN=${CA_CN}" \
  -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
CRT_SHA_BEFORE="$(sha256sum "${CADIR}/root.crt" | cut -d' ' -f1)"
KEY_SHA_BEFORE="$(sha256sum "${CADIR}/root.key" | cut -d' ' -f1)"

# ── 1) Generate with the external CA via flags ─────────────────────
OUT="${W}/out"
LOG="$(bash "${GEN}" "${OUT}" --ca-cert "${CADIR}/root.crt" --ca-key "${CADIR}/root.key" 2>&1)"
[ $? -eq 0 ] && ok "generator exits 0 with external CA" || { bad "generator failed: ${LOG}"; }

echo "${LOG}" | grep "Using PROVIDED external CA" >/dev/null && ok "announced external-CA issuer path" || bad "did not announce external CA"

# Provided CA published as the trust anchor, source untouched, key not leaked.
if cmp -s "${CADIR}/root.crt" "${OUT}/certs/cluster-ca.crt"; then ok "published cluster-ca.crt == provided CA"; else bad "cluster-ca.crt != provided CA"; fi
[ ! -f "${OUT}/certs/cluster-ca.key" ] && ok "CA private key NOT written into output dir" || bad "CA key leaked into output dir"
[ "$(sha256sum "${CADIR}/root.crt" | cut -d' ' -f1)" = "${CRT_SHA_BEFORE}" ] && ok "source CA cert untouched" || bad "source CA cert modified"
[ "$(sha256sum "${CADIR}/root.key" | cut -d' ' -f1)" = "${KEY_SHA_BEFORE}" ] && ok "source CA key untouched" || bad "source CA key modified"
echo "${LOG}" | grep -c 'BEGIN .*PRIVATE KEY' >/dev/null && [ "$(echo "${LOG}" | grep -c 'BEGIN .*PRIVATE KEY')" -eq 0 ] 2>/dev/null
[ "$(echo "${LOG}" | grep -c 'BEGIN .*PRIVATE KEY')" -eq 0 ] && ok "no PEM key material in output" || bad "key material in output"

# ── Every leaf chains to + is issued by the PROVIDED CA ────────────
PWJSON="${OUT}/keystores/passwords.json"
for svc in "${EXPECT[@]}"; do
  ks="${OUT}/keystores/${svc}.keystore.jks"
  [ -f "${ks}" ] || { bad "${svc}: keystore missing"; continue; }
  keytool -exportcert -keystore "${ks}" -storepass "$(pw "${PWJSON}" "${svc}")" -alias "${svc}" -rfc 2>/dev/null > "${W}/leaf.pem"
  if openssl verify -CAfile "${CADIR}/root.crt" "${W}/leaf.pem" >/dev/null 2>&1; then ok "${svc}: verifies against PROVIDED CA"; else bad "${svc}: does NOT verify against provided CA"; fi
  openssl x509 -in "${W}/leaf.pem" -noout -issuer 2>/dev/null | grep "${CA_CN}" >/dev/null && ok "${svc}: issuer = provided CA CN" || bad "${svc}: wrong issuer"
done

# ── Truststore bundles the provided CA ─────────────────────────────
keytool -exportcert -keystore "${OUT}/keystores/truststore.jks" -storepass "$(pw "${PWJSON}")" \
  -alias "${BRAND}-cluster-ca" -rfc 2>/dev/null > "${W}/ts.pem"
tsfp="$(openssl x509 -in "${W}/ts.pem" -noout -fingerprint -sha256 2>/dev/null)"
cafp="$(openssl x509 -in "${CADIR}/root.crt" -noout -fingerprint -sha256 2>/dev/null)"
[ -n "${tsfp}" ] && [ "${tsfp}" = "${cafp}" ] && ok "truststore.jks contains the PROVIDED CA" || bad "truststore CA != provided CA"

# ── 2) Negative: cert/key MISMATCH -> non-zero + clear message ──────
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${CADIR}/wrong.key" 2>/dev/null
MLOG="$(bash "${GEN}" "${W}/out-mismatch" --ca-cert "${CADIR}/root.crt" --ca-key "${CADIR}/wrong.key" 2>&1)"; mrc=$?
[ "${mrc}" -ne 0 ] && ok "mismatch exits non-zero (rc=${mrc})" || bad "mismatch did not fail"
echo "${MLOG}" | grep "does not match" >/dev/null && ok "mismatch prints a clear error" || bad "mismatch error unclear"
[ "$(echo "${MLOG}" | grep -c 'BEGIN .*PRIVATE KEY')" -eq 0 ] && ok "no key material on mismatch" || bad "key material on mismatch"

# ── 3) Negative: only one of the pair -> 'provide BOTH' ────────────
OLOG="$(bash "${GEN}" "${W}/out-one" --ca-cert "${CADIR}/root.crt" 2>&1)"; orc=$?
[ "${orc}" -ne 0 ] && echo "${OLOG}" | grep "provide BOTH" >/dev/null && ok "single-half input -> 'provide BOTH' error" || bad "single-half input not rejected"

# ── 4) An Ed25519 CA (Vault 1.21 takes one; Studio now accepts it) ─────────
# Signing with an Ed25519 key takes no digest flag; the leaf chain must still verify.
ECA="${W}/ed-ca"; mkdir -p "${ECA}"
openssl req -x509 -newkey ed25519 -nodes -days 30 -keyout "${ECA}/ca.key" -out "${ECA}/ca.crt" \
  -subj "/CN=Ed25519 Test CA" -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
ELOG="$(bash "${GEN}" "${W}/out-ed" --ca-cert "${ECA}/ca.crt" --ca-key "${ECA}/ca.key" 2>&1)"; erc=$?
[ "${erc}" -eq 0 ] && ok "an Ed25519 CA is accepted (rc=0)" || { bad "an Ed25519 CA failed (rc=${erc}): $(echo "${ELOG}" | tail -2)"; }
EPW="${W}/out-ed/keystores/passwords.json"
if [ -s "${EPW}" ]; then
  eks="$(ls "${W}"/out-ed/keystores/*-api.keystore.jks 2>/dev/null | head -1)"; esvc="$(basename "${eks}" .keystore.jks)"
  keytool -exportcert -keystore "${eks}" -storepass "$(pw "${EPW}" "${esvc}")" -alias "${esvc}" -rfc 2>/dev/null > "${W}/eleaf.pem"
  openssl verify -CAfile "${ECA}/ca.crt" "${W}/eleaf.pem" >/dev/null 2>&1 \
    && ok "${esvc}: leaf verifies against the Ed25519 CA" || bad "${esvc}: leaf does NOT verify against the Ed25519 CA"
else bad "no passwords.json from the Ed25519 CA run"; fi

echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

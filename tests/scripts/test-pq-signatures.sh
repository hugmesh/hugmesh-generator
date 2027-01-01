#!/usr/bin/env bash
# test-pq-signatures.sh — the ML-DSA-87 signature beside Ed25519, and the P-384 SSH keys.
#
# Runs the real node verifiers, provenance.sh, publish-images' key checks via provenance, the real
# provision.sh functions and gen-provision-keys.sh. No root, network or Java. Needs OpenSSL 3.5
# (ML-DSA); the alpine:3 CI job has it.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=tests/lib/guard-preflight.sh
. "${REPO}/tests/lib/guard-preflight.sh"
guard_require_tools openssl jq base64 ssh-keygen
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
cd "${WORK}" || exit 2
openssl genpkey -algorithm ML-DSA-87 -out pq.pem 2>/dev/null \
    || guard_require_capability "openssl cannot mint ML-DSA-87 keys (needs 3.5)"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
yes_() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then ok "${n}"; else bad "${n}"; fi; }
no_()  { local n="$1"; shift; if "$@" >/dev/null 2>&1; then bad "${n} (accepted)"; else ok "${n}"; fi; }

openssl genpkey -algorithm ML-DSA-87 -out pq2.pem 2>/dev/null
openssl genpkey -algorithm ed25519 -out ed.pem 2>/dev/null
pub64() { openssl pkey -in "$1" -pubout -outform DER | base64 -w0; }
sig64() { openssl pkeyutl -sign -inkey "$1" -rawin -in "$2" | base64 -w0; }

echo "== node verifiers: every *_verify_export"
LIB="${REPO}/specs/usr/lib/hugmesh"
BODY='{"meshId":"m","nodeId":"n","node":"n","machineKeyFp":"fp","generation":7,"operators":[],"domains":[],"intents":[],"tunnels":[],"volumes":[],"onions":[],"assignments":[],"pools":[]}'
echo "{\"body\":${BODY}}" > body.json
n=0
for row in registry:verify_export:canonical_bytes domain:domain_verify_export:domain_canonical_bytes \
           golive:golive_verify_export:golive_canonical_bytes storage:storage_verify_export:storage_canonical_bytes \
           tor:tor_verify_export:tor_canonical_bytes vpn:vpn_verify_export:vpn_canonical_bytes; do
    IFS=: read -r lib gate canon <<<"${row}"
    run() { bash -c '. "$1/registry-verify.sh"; . "$1/$2-verify.sh"; shift 2; "$@"' _ "${LIB}" "${lib}" "$@"; }
    if ! run "${canon}" body.json > c.bin 2>/dev/null || [ ! -s c.bin ]; then bad "${lib}: no canonical bytes for the sample body"; continue; fi
    n=$((n+1))
    mkenv() { jq -n --argjson b "${BODY}" --arg s "$(sig64 ed.pem c.bin)" --arg q "$1" \
        '{body:$b,signed:true,signature:$s} + (if $q=="" then {} else {signaturePq:$q} end)'; }
    mkenv "$(sig64 pq.pem c.bin)" > both.json
    mkenv "" > edonly.json
    mkenv "$(sig64 pq2.pem c.bin)" > foreign.json
    mkenv "$(sig64 ed.pem c.bin)" > edtwice.json
    jq '.body.generation=8' both.json > tampered.json
    rm -rf k; mkdir k; pub64 ed.pem > k/registry-pub.ed25519
    yes_ "${lib}: no ML-DSA key baked, Ed25519 alone is accepted"  run "${gate}" edonly.json k/registry-pub.ed25519
    yes_ "${lib}: no ML-DSA key baked, an extra signature is fine" run "${gate}" both.json k/registry-pub.ed25519
    pub64 pq.pem > k/registry-pub.mldsa87
    yes_ "${lib}: key baked, both signatures verify"               run "${gate}" both.json k/registry-pub.ed25519
    no_  "${lib}: key baked, signaturePq missing"                  run "${gate}" edonly.json k/registry-pub.ed25519
    no_  "${lib}: key baked, signaturePq from another key"         run "${gate}" foreign.json k/registry-pub.ed25519
    no_  "${lib}: key baked, Ed25519 signature in signaturePq"     run "${gate}" edtwice.json k/registry-pub.ed25519
    no_  "${lib}: key baked, tampered body"                        run "${gate}" tampered.json k/registry-pub.ed25519
    jq '.signature="AAAA"' both.json > badsig.json
    no_  "${lib}: a good ML-DSA signature does not excuse a bad Ed25519 one" run "${gate}" badsig.json k/registry-pub.ed25519
    : > k/registry-pub.mldsa87
    no_  "${lib}: an emptied ML-DSA key file fails closed"         run "${gate}" both.json k/registry-pub.ed25519
done
[ "${n}" -eq 6 ] && ok "all 6 verifiers were exercised" || bad "only ${n} of 6 verifiers exercised"

echo "== provenance.sh"
PV="${REPO}/scripts/provenance.sh"; mkdir r; echo '{"a":1}' > r/.hugmesh-provenance.json
openssl pkey -in ed.pem -pubout -out ed.pub; openssl pkey -in pq.pem -pubout -out pq.pub
yes_ "sign with both keys" bash "${PV}" sign --repo-dir r --key ed.pem --key-pq pq.pem
cp r/.hugmesh-provenance.json.sig-mldsa87 s1
bash "${PV}" sign --repo-dir r --key ed.pem --key-pq pq.pem 2>/dev/null
yes_ "re-signing gives the same bytes (publish stays a no-op)" cmp s1 r/.hugmesh-provenance.json.sig-mldsa87
yes_ "verify with both keys" bash "${PV}" verify --repo-dir r --pub ed.pub --pub-pq pq.pub
yes_ "a verifier that knows only Ed25519 still works" bash "${PV}" verify --repo-dir r --pub ed.pub
no_  "an Ed25519 key offered as the ML-DSA one" bash "${PV}" verify --repo-dir r --pub ed.pub --pub-pq ed.pub
no_  "signing with an Ed25519 key as --key-pq" bash "${PV}" sign --repo-dir r --key ed.pem --key-pq ed.pem
bash "${PV}" sign --repo-dir r --key ed.pem 2>/dev/null
no_  "a re-sign without the second key drops the stale signature, so --pub-pq fails" bash "${PV}" verify --repo-dir r --pub ed.pub --pub-pq pq.pub

echo "== provision.sh functions"
PROV="${REPO}/specs/etc/keys-provision/provision.sh"
fn() { sed -n "/^$1() {/,/^}/p" "${PROV}"; }
mkdir -p base/device-registry reg; pub64 pq.pem > base/device-registry/registry-pub.mldsa87
{ echo 'log(){ :; }; warn(){ :; }; BASE=base'; fn stage_registry_pq_pub; echo 'stage_registry_pq_pub reg'; } > f.sh; bash f.sh
yes_ "the ML-DSA half is staged beside the Ed25519 one" cmp base/device-registry/registry-pub.mldsa87 reg/registry-pub.mldsa87
[ "$(grep -c '^ *stage_registry_pq_pub "\${reg_dir}"' "${PROV}")" -eq "$(grep -c '^ *cp -f "\${BASE}/device-registry/registry-pub.ed25519"' "${PROV}")" ] \
    && ok "every place that stages registry-pub.ed25519 stages the ML-DSA half" || bad "a registry-pub.ed25519 staging site misses stage_registry_pq_pub"
for v in 1.37.0:3 1.36.0:3 1.35.9:0; do
    cp "${REPO}/specs/etc/kubernetes/kubeadm-config.yaml" kc.yaml
    { echo "kubeadm(){ echo v${v%%:*}; }"; fn kubeadm_restrict_tls_groups; echo 'kubeadm_restrict_tls_groups kc.yaml; kubeadm_restrict_tls_groups kc.yaml'; } > f.sh; bash f.sh
    got="$(grep -c 'name: tls-curve-preferences' kc.yaml)"
    [ "${got}" -eq "${v##*:}" ] && ok "kubeadm ${v%%:*}: ${got} curve lists" || bad "kubeadm ${v%%:*}: ${got} curve lists, want ${v##*:}"
done
for f in kubelet-config.yaml kubeadm-config.yaml; do   # a joining worker gets the kubeadm copy, not its own file
    got="$(awk '/^---/{k=0} /^kind: KubeletConfiguration/{k=1} k && /^tlsMinVersion:/{print $2}' "${REPO}/specs/etc/kubernetes/${f}")"
    [ "${got}" = VersionTLS13 ] && ok "${f}: kubelet is TLS 1.3 only" || bad "${f}: kubelet tlsMinVersion is '${got}', want VersionTLS13"
done
# The KEYS stick's kubeadm-config.yaml replaces the baked one, so a setting in only one of them is lost.
plain() { sed -E 's/[[:space:]]+#.*$//; /^[[:space:]]*(#|$)/d' "$1"; }
d="$(diff <(plain "${REPO}/keys-template/kubernetes/kubeadm-config.yaml") <(plain "${REPO}/specs/etc/kubernetes/kubeadm-config.yaml"))" \
    && ok "the stick's kubeadm-config.yaml has the same settings as the baked one" \
    || bad "the stick's kubeadm-config.yaml differs from the baked one: ${d}"

echo "== minted SSH keys are P-384"
if out="$(ROLE=pki bash "${REPO}/scripts/gen-provision-keys.sh" --help 2>&1)" && grep -q -- '--registry-pub-pq' <<<"${out}"; then ok "--registry-pub-pq is documented"; else bad "--registry-pub-pq missing from --help"; fi
openssl pkey -in ed.pem -pubout -out reg.pub
gen() { local o="$1"; shift; bash "${REPO}/scripts/gen-provision-keys.sh" -r mesh-extension -o "${o}" --registry-pub reg.pub "$@" > gen.log 2>&1; }
if gen g1 --registry-pub-pq pq.pub; then ok "gen-provision-keys.sh accepts an ML-DSA-87 public key"; else bad "gen-provision-keys.sh failed: $(tail -2 gen.log)"; fi
yes_ "the staged key is the one the node verifier reads" cmp <(pub64 pq.pem) g1/device-registry/registry-pub.mldsa87
no_  "an Ed25519 key offered as --registry-pub-pq" gen g2 --registry-pub-pq reg.pub
no_  "an ML-DSA PRIVATE key offered as --registry-pub-pq" gen g3 --registry-pub-pq pq.pem
[ -z "$(find g2 g3 -name registry-pub.mldsa87 2>/dev/null)" ] && ok "a refused key leaves nothing staged" || bad "a refused key was left staged"
minted="$(find g1/ssh -name '*.pub' -exec awk '{print $1}' {} + | sort -u)"
[ "${minted}" = ecdsa-sha2-nistp384 ] && ok "every minted SSH key is P-384" || bad "minted SSH key types: ${minted}"
left="$(grep -rnE 'ssh-keygen.*-t ed25519' "${REPO}/scripts" "${REPO}/specs" "${REPO}/Makefile" "${REPO}/studio/hugmesh_studio" --include='*' 2>/dev/null)"
[ -z "${left}" ] && ok "nothing that ships mints an Ed25519 SSH key" || bad "still mints Ed25519: ${left}"

echo "== weak-crypto detection rules"
grep -q '^include \$RULE_PATH/weak-crypto.rules' "${REPO}/specs/etc/snort/snort.conf" && ok "snort.conf loads weak-crypto.rules" || bad "snort.conf does not load weak-crypto.rules"
sids="$(grep -oE 'sid:[0-9]+' "${REPO}"/specs/etc/snort/rules/*.rules | sed 's/.*://' | sort | uniq -d)"
[ -z "${sids}" ] && ok "rule ids are unique" || bad "duplicate sids: ${sids}"

echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

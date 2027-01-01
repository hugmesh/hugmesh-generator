#!/usr/bin/env bash
# test-vault-init.sh: hugmesh-vault-init sets a new Vault up once, never shows or loses its
# keys, and never replaces a key a KEYS stick already has. Offline: kubectl, blkid and mount
# are stubs; Secrets and the stick are folders.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOOL="${REPO}/specs/usr/sbin/hugmesh-vault-init"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', expected '$3'"; fi; }
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT; export W
mkdir -p "${W}/bin"
cat > "${W}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${W}/calls"
case "$*" in
    *"vault status"*) [ -n "${S_DOWN:-}" ] && exit 1; [ -f "${W}/up" ] && echo "{\"initialized\": $(cat "${W}/up"), \"sealed\": $(cat "${W}/sealed")}"; exit 2 ;;
    *"operator init"*) [ -z "${S_INIT_FAIL:-}" ] || exit 1; echo true > "${W}/up"; echo '{"unseal_keys_b64":["UNSEAL-SECRET"],"root_token":"ROOT-SECRET"}' ;;
    *"operator unseal"*) read -r k; [ "$k" = UNSEAL-SECRET ] || exit 1; echo false > "${W}/sealed" ;;
    *"secrets list"*) read -r t; [ "$t" = ROOT-SECRET ] && [ -z "${S_KV_FAIL:-}" ] || exit 1 ;;
    *"kv get"*) c="${*: -1}"; c="${c#*-mount=secret }"; f="${W}/kv/$(tr / _ <<<"${c%% *}")"
        [ -z "${S_READ_FAIL:-}" ] || exit 0
        if [ -f "$f" ]; then jq -c '{data: {data: .}}' "$f"; else echo '{}'; fi ;;
    *"kv put"*) c="${*: -1}"; c="${c#*-mount=secret }"; read -r t; [ "$t" = ROOT-SECRET ] || exit 1; cat > "${W}/kv/$(tr / _ <<<"${c%% *}")" ;;
    "get secrets -A"*) cat "${W}/secrets.json" ;;
    "get externalsecrets -A --no-headers"*) [ -z "${S_NO_ES:-}" ] || exit 0
        c=$(($(cat "${W}/polls" 2>/dev/null || echo 0) + 1)); echo "$c" > "${W}/polls"
        if [ -n "${S_GROW:-}" ] && [ "$c" = 1 ]; then echo one; else printf 'one\ntwo\n'; fi ;;
    "get externalsecrets -A"*) cat "${W}/es.json" ;;
    *"create namespace"*) echo NS ;;
    *"create secret generic"*) set -- "$@"; ns="$2"; name="$6"; f="${7#--from-file=}"; echo "SECRET $ns $name ${f%%=*} $(base64 -w0 < "${f#*=}")" ;;
    "apply -f -") while read -r a ns n k v; do [ "$a" = SECRET ] || continue; [ -z "${S_PUT_FAIL:-}" ] || exit 1; echo "{\"data\":{\"$k\":\"$v\"}}" > "${W}/s/$ns.$n"; done ;;
    *"get secret"*) cat "${W}/s/$2.$5" 2>/dev/null ;;
esac
STUB
printf '#!/bin/sh\n[ -d "$W/stick" ] && echo /dev/stick\n' > "${W}/bin/blkid"
printf '#!/bin/sh\nrmdir "$2" && ln -s "$W/stick" "$2"\n' > "${W}/bin/mount"
printf '#!/bin/sh\nrm "$1" && mkdir "$1"\n' > "${W}/bin/umount"
chmod +x "${W}/bin/"*; echo x > "${W}/kc"
b64() { printf %s "$1" | base64 -w0; }
echo "{\"items\":[{\"metadata\":{\"namespace\":\"a\",\"name\":\"db\"},\"data\":{\"pw\":\"$(b64 'SVC-"SECRET $x')\",\"ph\":\"$(b64 PLACEHOLDER-1)\"}}]}" > "${W}/secrets.json"
cat > "${W}/es.json" <<'JSON'
{"items":[{"metadata":{"namespace":"a","name":"db-es"},"spec":{"secretStoreRef":{"name":"hugmesh-vault"},"target":{"name":"db"},"data":[
  {"secretKey":"pw","remoteRef":{"key":"hugmesh/db","property":"password"}},
  {"secretKey":"ph","remoteRef":{"key":"hugmesh/db","property":"other"}},
  {"secretKey":"none","remoteRef":{"key":"hugmesh/gone","property":"x"}}]}},
 {"metadata":{"namespace":"a","name":"mtls"},"spec":{"dataFrom":[{"sourceRef":{}}]}}]}
JSON
fresh() { rm -rf "${W}/kv" "${W}/s" "${W}/st" "${W}/stick" "${W}/calls" "${W}/polls"; mkdir -p "${W}/s" "${W}/kv"; echo false > "${W}/up"; echo true > "${W}/sealed"; }
run() { env "${E[@]}" PATH="${W}/bin:${PATH}" KUBECONFIG="${W}/kc" HUGMESH_VAULT_STATE="${W}/st" VAULT_WAIT_TRIES=1 VAULT_WAIT_STEP=0 HUGMESH_REQUEST_TRIES=3 HUGMESH_REQUEST_PAUSE=0 bash "${TOOL}" "$@" >> "${W}/out" 2>&1; }
E=(A=1); : > "${W}/out"
sec() { jq -r '.data[]' "${W}/s/$1" 2>/dev/null | base64 -d; }

echo "== a new Vault, the stick plugged in =="
fresh; mkdir -p "${W}/stick/vault"; echo "PLACEHOLDER-abc" > "${W}/stick/vault/token"
run; is "it works" "$?" 0
is "Vault is open" "$(cat "${W}/sealed")" false
is "the unseal key is in the cluster" "$(sec vault.vault-unseal)" UNSEAL-SECRET
is "the token is in the cluster" "$(sec vault.vault-bootstrap)" ROOT-SECRET
is "every namespace that asks for certificates has the token" "$(for n in external-secrets hugmesh-pki hugmesh-backend hugmesh-frontend devops; do sec "$n.vault-token"; done)" "ROOT-SECRETROOT-SECRETROOT-SECRETROOT-SECRETROOT-SECRET"
is "both are on the stick; the generator's placeholder gave way" "$(cat "${W}/stick/vault/unseal-key" "${W}/stick/vault/token")" "UNSEAL-SECRETROOT-SECRET"
is "and no longer on the disk" "$(find "${W}/st" -type f | wc -l)" 0
is "the certificate job starts over" "$(grep -c 'delete pod -l job-name=vault-pki-init' "${W}/calls")" 1
rm -f "${W}/calls"; run; is "a second run is harmless" "$?" 0
is "and does not set Vault up again" "$(grep -c 'operator init' "${W}/calls")" 0

echo "== no stick =="
fresh; run; is "it says the keys are not saved yet" "$?" 3
is "Vault works meanwhile" "$(cat "${W}/sealed")" false
is "the keys wait on the disk, for root only" "$(stat -c %a "${W}/st" "${W}/st/unseal-key" "${W}/st/token" | xargs)" "700 600 600"
mkdir -p "${W}/stick"; run save; is "save puts them on the stick later" "$?" 0
is "both of them" "$(cat "${W}/stick/vault/unseal-key" "${W}/stick/vault/token")" "UNSEAL-SECRETROOT-SECRET"

echo "== nothing gets lost or replaced =="
fresh; mkdir -p "${W}/stick/vault"; printf OTHER > "${W}/stick/vault/unseal-key"; run
[ "$?" -ne 0 ] && ok "a stick with another site's key is refused" || bad "another site's stick was accepted"
is "and its key is still there" "$(cat "${W}/stick/vault/unseal-key")" OTHER
is "while the new keys stay on the disk" "$(cat "${W}/st/unseal-key")" UNSEAL-SECRET
fresh; mkdir -p "${W}/stick/vault"; chmod 500 "${W}/stick/vault"; mv "${W}/out" "${W}/out1"; run; rc=$?; chmod 700 "${W}/stick/vault"
if [ "$(id -u)" = 0 ]; then ok "a write-protected stick (skipped: root ignores permissions)"; else
    is "a write-protected stick is named as the reason" "${rc} $(grep -c 'write-protected' "${W}/out")" "1 1"
    is "and the keys wait on the disk" "$(cat "${W}/st/unseal-key" "${W}/st/token")" "UNSEAL-SECRETROOT-SECRET"
fi
cat "${W}/out1" >> "${W}/out"
fresh; E=(S_PUT_FAIL=1); run; [ "$?" -ne 0 ] && ok "the cluster refusing a Secret is an error" || bad "a refused Secret went unnoticed"
is "the keys survived it" "$(cat "${W}/st/unseal-key" "${W}/st/token")" "UNSEAL-SECRETROOT-SECRET"
E=(A=1); run; is "and the next run finishes the job" "$(sec vault.vault-unseal)" UNSEAL-SECRET
fresh; E=(S_INIT_FAIL=1); run; [ "$?" -ne 0 ] && ok "a failed setup is an error" || bad "a failed setup went unnoticed"
E=(A=1); run; is "and can be tried again" "$(sec vault.vault-unseal)" UNSEAL-SECRET
fresh; echo true > "${W}/up"; run; [ "$?" -ne 0 ] && ok "a Vault someone else set up is left alone" || bad "it went on without the keys"
is "no empty key was handed out" "$(find "${W}/s" -type f | wc -l)" 0
fresh; E=(S_DOWN=1); run; [ "$?" -ne 0 ] && ok "a Vault that does not answer is an error" || bad "it went on without Vault"
E=(A=1); fresh; run status; is "status changes nothing" "$(grep -cE 'operator|apply' "${W}/calls")" 0

echo "== the services' passwords =="
fresh; mkdir -p "${W}/stick"; run; is "a new Vault is filled" "$?" 0
is "with the password, and without the placeholder" "$(jq -cS . "${W}/kv/hugmesh_db")" '{"password":"SVC-\"SECRET $x"}'
is "a password the cluster does not have makes no entry" "$(ls "${W}/kv")" hugmesh_db
is "the services are told to look again" "$(grep -c 'annotate externalsecrets -A --all force-sync=' "${W}/calls")" 1
echo '{"password":"NEWER"}' > "${W}/kv/hugmesh_db"; run fill; is "fill can run again" "$?" 0
is "and keeps what Vault already has" "$(jq -r .password "${W}/kv/hugmesh_db")" NEWER
is "and leaves no copy of the keys on the disk" "$(find "${W}/st" -type f | wc -l)" 0
fresh; mkdir -p "${W}/stick"; E=(S_READ_FAIL=1); run; is "an entry that cannot be read is an error" "$?" 1
is "and is not written" "$(ls "${W}/kv" | wc -l)" 0
is "the keys are on the stick all the same" "$(cat "${W}/stick/vault/token")" ROOT-SECRET
fresh; E=(S_KV_FAIL=1); run; run fill; is "without the stick, fill keeps the waiting keys" "$(cat "${W}/st/token")" ROOT-SECRET
cp "${W}/out" "${W}/out1"; : > "${W}/out"
fresh; mkdir -p "${W}/stick"; E=(S_NO_ES=1); run; is "services that have not asked yet are an error" "$?" 1
is "which says so, and how to go on" "$(grep -c 'NOT in Vault.*fill$' "${W}/out")" 1
is "and nothing claims to be finished" "$(grep -cE 'now has the passwords|Vault is open' "${W}/out")" 0
is "the keys did not wait for that to reach the stick" "$(cat "${W}/stick/vault/token")" ROOT-SECRET
E=(A=1); run fill; is "fill does the rest later" "$? $(ls "${W}/kv")" "0 hugmesh_db"
fresh; mkdir -p "${W}/stick"; E=(S_GROW=1); run; is "it waits until no new service asks" "$? $(cat "${W}/polls")" "0 3"
cat "${W}/out1" >> "${W}/out"
E=(A=1)

echo "== a real bundle: everything the generator makes reaches Vault =="
# The generator writes straight into a Vault when it has one. Record what it would write there
# (names only), and compare with what "fill" copies out of the bundle it puts on the stick.
G="${W}/gen"; mkdir -p "${G}/bin" "${G}/out"; : > "${G}/want"
printf '#!/bin/bash\n[ "$1 $2" = "kv put" ] || exit 0\nshift 2\nfor a; do case "$a" in -*) ;; *=*) echo "${p#secret/}#${a%%%%=*}" >> "$G/want" ;; *) p="$a" ;; esac; done\n' > "${G}/bin/vault"; chmod +x "${G}/bin/vault"
G="${G}" PATH="${G}/bin:${PATH}" BRAND=hugmesh CLUSTER_DOMAIN=example.org VAULT_ADDR=http://127.0.0.1:1 VAULT_TOKEN=x bash "${REPO}/scripts/gen-cluster-secrets.sh" --out "${G}/out" > "${G}/log" 2>&1
python3 - "${REPO}" "${G}/out/secrets.json" "${W}" <<'PY'
import base64, glob, json, sys, yaml
repo, bundle, w = sys.argv[1:]
b64 = lambda v: base64.b64encode(str(v).encode()).decode()
json.dump({"items": [{"metadata": {"namespace": ns, "name": n}, "data": {k: b64(v) for k, v in d.items()}}
                     for ns, x in json.load(open(bundle)).items() if isinstance(x, dict)
                     for n, d in x.items() if isinstance(d, dict)]}, open(w + "/secrets.json", "w"))
es = []
for f in glob.glob(repo + "/specs/cluster/manifests/**/*.yaml", recursive=True):
    try: es += [d for d in yaml.safe_load_all(open(f)) if isinstance(d, dict) and d.get("kind") == "ExternalSecret"]
    except yaml.YAMLError: pass
json.dump({"items": es}, open(w + "/es.json", "w"))
PY
E=(A=1); fresh; mkdir -p "${W}/stick"; run; is "the real bundle is copied" "$?" 0
( cd "${W}/kv" && for f in *; do jq -r --arg f "${f/_//}" 'keys[] | "\($f)#\(.)"' "$f"; done ) | sort -u > "${G}/got"
asked="$(jq -r '.items[].spec | (.data[]?.remoteRef | "\(.key)#\(.property)"), (.dataFrom[]?.extract.key // empty | "\(.)#*")' "${W}/es.json" | sort -u)"
# mail is the operator's own mail account: the bundle has no Secret for it.
is "nothing a service asks for is left out" "$(sort -u "${G}/want" | comm -23 - "${G}/got" | while IFS='#' read -r d k; do grep -qxF -e "$d#$k" -e "$d#*" <<<"${asked}" && [ "$d" != hugmesh/mail ] && echo "$d#$k"; done | xargs)" ""
is "the comparison is not empty" "$([ "$(sort -u "${G}/want" | wc -l)" -gt 100 ] && [ "$(wc -l < "${G}/got")" -gt 100 ] && echo yes)" yes
is "sign-in gets every app's secret" "$(jq 'length' "${W}/kv/hugmesh_casdoor-apps")" "$(grep -c '^hugmesh/casdoor-apps#' <(sort -u "${G}/want"))"

echo "== the keys are never shown =="
is "not in any output" "$(grep -cE 'UNSEAL-SECRET|ROOT-SECRET|SVC-' "${W}/out")" 0
fresh; run; is "not in any command line" "$(grep -cE 'UNSEAL-SECRET|ROOT-SECRET|SVC-' "${W}/calls")" 0

echo "== every image that can run Vault has the command =="
for b in $(cd "${REPO}" && grep -l '/usr/sbin/hugmesh-mesh-enroll"' build-*-stage4.sh); do
    if grep -F 'usr/sbin/hugmesh-vault-init" "${SYSROOT}/usr/sbin/hugmesh-vault-init"' "${REPO}/${b}" >/dev/null; then ok "${b}"; else bad "${b} does not install it"; fi
done

echo "== test-vault-init: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

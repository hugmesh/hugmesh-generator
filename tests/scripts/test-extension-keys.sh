#!/usr/bin/env bash
# test-extension-keys.sh: hugmesh-extension-keys collects one desktop's join details on the
# control plane, and seal-mesh-extension-keys.sh --join turns them into a token the
# extension node's own unsealing accepts. Offline: kubectl, kubeadm and headscale are
# stubs; the KEYS folder comes from the real generator, the cryptography is real.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOOL="${REPO}/specs/usr/sbin/hugmesh-extension-keys"
SEAL="${REPO}/scripts/seal-mesh-extension-keys.sh"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', expected '$3'"; fi; }
for t in jq openssl python3 tar; do command -v "$t" >/dev/null || { echo "FAIL ${t} is required"; exit 2; }; done
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT; export W
mkdir -p "${W}/bin"
TOK=abcdef.0123456789abcdef VPNKEY=SECRETVPNKEY00
cat > "${W}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "config view"*) echo -n "https://kube-api.mesh.example:6443" ;;
    "version -o json") [ -z "${S_DOWN:-}" ] || exit 1; echo '{"serverVersion":{"gitVersion":"v1.31.4"}}' ;;
    "-n hugmesh-pki get configmap"*) python3 - "${W}/app-conf.yaml" <<'PY'
import json, re, sys
t = open(sys.argv[1]).read()
body = re.sub(r"(?m)^    ", "", t.split("app.conf.template: |\n", 1)[1])
print(json.dumps({"items": [{"metadata": {"name": "other"}, "data": {}},
                            {"metadata": {"name": "casdoor-app-conf"}, "data": {"app.conf.template": body}}]}))
PY
    ;;
    *) exit 9 ;;
esac
STUB
cat > "${W}/bin/kubeadm" <<'STUB'
#!/usr/bin/env bash
echo "kubeadm $*" >> "${W}/calls"
case "$*" in "token create"*) [ -z "${S_NOTOKEN:-}" ] || exit 1; echo abcdef.0123456789abcdef ;; esac
STUB
cat > "${W}/bin/headscale" <<'STUB'
#!/usr/bin/env bash
echo "headscale $*" >> "${W}/calls"
[ -z "${S_NOKEY:-}" ] || exit 1
echo '{"user":"hugmesh","id":"3","key":"SECRETVPNKEY00","expiration":{"seconds":1}}'
STUB
chmod +x "${W}/bin/"*
# the site's real sign-in setting, so a renamed key or map breaks this test
cp "${REPO}/specs/cluster/manifests/casdoor/app-conf-configmap.yaml" "${W}/app-conf.yaml"
ORIGIN="$(sed -n 's/^ *origin = "\(.*\)"$/\1/p' "${W}/app-conf.yaml")"
newca() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1.key" -out "$1.crt" -days 30 -subj "/CN=$2" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1; }
newca "${W}/ca" mesh; newca "${W}/k8s" kubernetes; newca "${W}/ca2" another
echo x > "${W}/kc"; echo 'MESH_USER="hugmesh"' > "${W}/enroll"
hs() { printf 'server_url: %s\nlisten_addr: 0.0.0.0:8080\n' "$1" > "${W}/hs.yaml"; }
hs https://10.213.77.10:8080
E=(A=1); : > "${W}/out"
run() { env "${E[@]}" PATH="${W}/bin:${PATH}" KUBECONFIG="${W}/kc" HUGMESH_MESH_CA="${W}/ca.crt" HUGMESH_K8S_CA="${W}/k8s.crt" \
    HUGMESH_HEADSCALE_CONF="${W}/hs.yaml" MESH_ENROLL_CONF="${W}/enroll" bash "${TOOL}" "$@" > "${W}/last" 2>&1; local r=$?; cat "${W}/last" >> "${W}/out"; return "${r}"; }
refused() { # WHAT, then the arguments: an error, and nothing made or left behind
    local what="$1"; shift; rm -rf "${W}/r" "${W}/calls"; : > "${W}/calls"
    if run "${W}/r" "$@"; then bad "${what}: accepted"
    elif [ -e "${W}/r" ] || grep -q preauthkeys "${W}/calls"; then bad "${what}: something was left behind"
    else ok "${what} is refused, and nothing is left"; fi
}

echo "== collecting =="
run "${W}/j" --hours 2; is "it works" "$?" 0
is "three files" "$(ls "${W}/j" | xargs)" "authkey cluster-ca.crt join.json"
is "readable by root only" "$(stat -c %a "${W}/j" "${W}/j/"* | sort -u | xargs)" "600 700"
is "the cluster's address" "$(jq -r .api_server "${W}/j/join.json")" kube-api.mesh.example:6443
is "the sign-in address is the site's" "$(jq -r .casdoor.issuer "${W}/j/join.json")" "${ORIGIN}"
is "the VPN control server" "$(jq -r .login_server "${W}/j/join.json")" https://10.213.77.10:8080
is "the Kubernetes CA's hash" "$(jq -r .ca_cert_hash "${W}/j/join.json")" \
    "sha256:$(openssl x509 -in "${W}/k8s.crt" -pubkey -noout | openssl ec -pubin -outform der 2>/dev/null | sha256sum | cut -d' ' -f1)"
is "the VPN key, nothing around it" "$(cat "${W}/j/authkey")" "${VPNKEY}"
is "both expire when asked" "$(grep -cE 'token create --ttl 2h|--expiration 2h' "${W}/calls")" 2
is "the VPN key works once only" "$(grep -c -- --reusable "${W}/calls")" 0
is "the CA key is not in it" "$(grep -l 'PRIVATE KEY' "${W}/j/"* | wc -l)" 0
run "${W}/j" && bad "an earlier folder was overwritten" || ok "an earlier folder is not overwritten"

echo "== refusals =="
hs http://127.0.0.1:8080; refused "a VPN address only this machine can reach"
hs ""; refused "an unknown VPN address"; hs https://10.213.77.10:8080
refused "a lifetime over a week" --hours 200
E=(S_DOWN=1); refused "a cluster that does not answer"
E=(S_NOTOKEN=1); refused "a cluster that gives no token"
E=(S_NOKEY=1); rm -rf "${W}/r"; : > "${W}/calls"; run "${W}/r"; is "no VPN key: an error" "$?" 1
is "and the join token is taken back" "$(grep -c 'token delete abcdef$' "${W}/calls")" 1
[ -e "${W}/r" ] && bad "a folder was left" || ok "and no folder is left"
E=(A=1)
grep -qE "${TOK}|${VPNKEY}" "${W}/out" && bad "a secret was shown" || ok "no secret was ever shown"

echo "== sealing it =="
(cd "${REPO}" && bash scripts/gen-provision-keys.sh -r mesh-extension -o "${W}/keys") > "${W}/gen" 2>&1 \
    && ok "the generator makes a mesh-extension folder" || { bad "gen-provision-keys.sh: $(tail -3 "${W}/gen")"; }
before="$(cd "${W}/keys" && find . -type f -exec sha256sum {} + | sort | sha256sum)"
seal() { bash "${SEAL}" "$@" > "${W}/last" 2>&1; }
seal "${W}/keys" "${W}/none" "${W}/ca.crt" "${W}/ca.key" desk-7 && bad "sealed without join details" || ok "without join details it is refused"
seal "${W}/keys" "${W}/s" "${W}/ca.crt" "${W}/ca.key" desk-7 --edge-ai --gpu all --join "${W}/j" --memory 8g \
    && ok "with --join it seals, among other options" || bad "sealing failed: $(cat "${W}/last")"
is "the KEYS folder is unchanged" "$(cd "${W}/keys" && find . -type f -exec sha256sum {} + | sort | sha256sum)" "${before}"
printf '#!/bin/sh\necho tmpfs\n' > "${W}/fs"; chmod +x "${W}/fs"; mkdir "${W}/ram"
( . "${REPO}/clients/docker-mesh-extension/lib/keys-bundle.sh"; HM_FSTYPE_CMD="${W}/fs" hm_unseal_keys "${W}/s/keys.hmkeys" "${W}/s/unlock.pem" "${W}/ram" ) > "${W}/last" 2>&1 \
    && ok "the desktop opens it" || bad "the desktop cannot open it: $(cat "${W}/last")"
pj() { jq -r "$1" "${W}/ram/$2"; }
is "with the token, the hash and the address" "$(pj '.kubernetes.join | .token + " " + .ca_cert_hash + " " + .api_server' provision.json)" \
    "${TOK} $(jq -r .ca_cert_hash "${W}/j/join.json") kube-api.mesh.example:6443"
is "the VPN control server" "$(pj .tailscale.login_server provision.json)" https://10.213.77.10:8080
is "the VPN key" "$(cat "${W}/ram/tailscale/authkey")" "${VPNKEY}"
is "and where an admin signs in" "$(pj '.issuer + " " + .client_id' casdoor.json)" "${ORIGIN} hugmesh-desktop"
grep -qE '"clientId": appname' "${REPO}/specs/cluster/manifests/casdoor/init-job.yaml" && grep -q 'appname = "hugmesh-desktop"' "${REPO}/specs/cluster/manifests/casdoor/init-job.yaml" \
    && ok "that sign-in client exists on the site" || bad "the site seeds no hugmesh-desktop client"

echo "== wrong join details =="
no() { rm -rf "${W}/s2"; seal "${W}/keys" "${W}/s2" "${W}/ca.crt" "${W}/ca.key" desk-7 --join "$2"; local r=$?; { [ "${r}" -ne 0 ] && [ ! -e "${W}/s2/keys.hmkeys" ]; } && ok "$1" || bad "$1: accepted"; }
v() { rm -rf "${W}/v"; cp -r "${W}/j" "${W}/v"; }
v; jq '.expires = 1' "${W}/j/join.json" > "${W}/v/join.json"; no "expired ones are refused" "${W}/v"
v; cp "${W}/ca2.crt" "${W}/v/cluster-ca.crt"; no "another mesh's are refused" "${W}/v"
v; rm "${W}/v/authkey"; no "incomplete ones are refused" "${W}/v"
v; jq '.token = "x"' "${W}/j/join.json" > "${W}/v/join.json"; no "a damaged token is refused" "${W}/v"
cp -r "${W}/keys" "${W}/keys2"; mkdir -p "${W}/keys2/certs"; cp "${W}/ca2.crt" "${W}/keys2/certs/cluster-ca.crt"
seal "${W}/keys2" "${W}/s3" "${W}/ca.crt" "${W}/ca.key" desk-7 --join "${W}/j" && bad "a KEYS folder of another mesh: accepted" || ok "a KEYS folder of another mesh is refused"

echo "== every image that can be the control plane has the command =="
for b in $(cd "${REPO}" && grep -l '/usr/sbin/hugmesh-vault-init"' build-*-stage4.sh); do
    grep -F 'usr/sbin/hugmesh-extension-keys" "${SYSROOT}/usr/sbin/hugmesh-extension-keys"' "${REPO}/${b}" >/dev/null && ok "${b}" || bad "${b} does not install it"
done
echo "== test-extension-keys: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

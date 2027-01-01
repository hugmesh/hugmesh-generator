#!/usr/bin/env bash
# test-pi-bootstrap.sh: a cluster started by a Raspberry Pi must be able to bring itself up.
# Three things used to stop it: Calico came only through ArgoCD (whose pods need Calico),
# ArgoCD was pinned to an x86 node that a Pi cluster does not have, and the bootstrap
# demanded a token for a repository anyone can read. Offline: kubectl and curl are stubs.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CNI="${REPO}/specs/cluster/bootstrap/install-cni.sh"
BOOT="${REPO}/specs/cluster/bootstrap/bootstrap.sh"
PROV="${REPO}/specs/etc/keys-provision/provision.sh"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', expected '$3'"; fi; }
has() { if grep -F -e "$2" "${W}/$3" >/dev/null 2>&1; then ok "$1"; else bad "$1: no '$2'"; fi; }
no()  { if grep -F -e "$2" "${W}/$3" >/dev/null 2>&1; then bad "$1: found '$2'"; else ok "$1"; fi; }
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT
mkdir -p "${W}/bin"
cat > "${W}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${W}/calls"
case "$*" in
    *"get deploy tigera-operator"*) [ -n "${S_OPERATOR:-}" ] ;;
    *"get nodes"*'type=="Ready"'*) [ -z "${S_NODES_FAIL:-}" ] || exit 1; printf '%s\n' "${S_READY:-False}" ;;
    *"get nodes"*arch*) [ -z "${S_NODES_FAIL:-}" ] || exit 1; printf '%s' "${S_ARCH-arm64}" ;;
    *"get deploy,statefulset"*) echo "Deployment argocd-server" ;;
    *"wait --for=condition=established"*) [ -z "${S_CRD_FAIL:-}" ] ;;
    *"apply"*"-f -"*) cat >/dev/null ;;
    *"get application hugmesh-root"*|*"get configmap lan-dns"*) exit 1 ;;
esac
STUB
cat > "${W}/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "${W}/calls"
case "$*" in
    *info/refs*) [ -n "${S_PUBLIC:-}" ]; exit ;;
    *tigera-operator.yaml*) while [ $# -gt 0 ]; do [ "$1" = -o ] && printf '%s' "${S_BODY:-operator}" > "$2"; shift; done ;;
esac
STUB
chmod +x "${W}/bin/"*
export W
# The real checksum belongs to the real file: the stubbed download gets its own.
sed "s/^CALICO_OPERATOR_SHA256=.*/CALICO_OPERATOR_SHA256=$(printf operator | sha256sum | cut -d' ' -f1)/" "${CNI}" > "${W}/cni.sh"
cni()  { : > "${W}/calls"; env PATH="${W}/bin:${PATH}" HUGMESH_CRD_TIMEOUT=0 "$@" bash "${W}/cni.sh" > "${W}/out" 2>&1; }
boot() { : > "${W}/calls"; env -u ARGOCD_REPO_TOKEN -u ARGOCD_REPO_PUBLIC -u ARGOCD_NODE_ARCH PATH="${W}/bin:${PATH}" HUGMESH_CRD_TIMEOUT=0 "$@" bash "${BOOT}" > "${W}/out" 2>&1; }

echo "== the pod network =="
cni; is "a fresh cluster gets the operator" "$?" 0
has "applied server-side (the CRD is too big otherwise)" "apply --server-side" calls
cni S_BODY=tampered; is "a download with another checksum is refused" "$?" 1
no "and not applied" "apply" calls
cni S_READY=True; is "a cluster that has a network says so" "$?" 3
no "and is left alone" "apply" calls
cni S_READY=$'False\nTrue'; is "one Ready node among several is enough" "$?" 3
cni S_NODES_FAIL=1; is "an unreadable node list is an error" "$?" 1
no "not a reason to install" "apply" calls
cni S_OPERATOR=1; is "a second run changes nothing" "$?" 0
no "no second apply" "apply" calls
cni S_CRD_FAIL=1; is "an operator that never registers is an error" "$?" 1
v="$(sed -n 's/^CALICO_VERSION="\(v[0-9.]*\)"$/\1/p' "${CNI}")"
t="$(sed -n 's/^ *targetRevision: \(v[0-9.]*\)\.x$/\1/p' "${REPO}/specs/cluster/apps/01-calico.yaml")"
is "same Calico release line as the ArgoCD application" "${v%.*}" "${t}"
is "same version as the emulator's image mirror" "$(sed -n 's/^CALICO_VERSION="\(.*\)"$/\1/p' "${REPO}/tests/qemu/registry-mirror.sh")" "${v}"
main="$(sed -n '/^main() {/,/^}/p' "${PROV}" | grep -oE '^ +provision_(calico|hugmesh|kubernetes)\b' | tr -d ' ' | tr '\n' ' ')"
is "first boot: cluster, then network, then ArgoCD" "${main}" "provision_kubernetes provision_calico provision_hugmesh "

echo "== the platform gets installed =="
boot ARGOCD_REPO_PUBLIC=1
has "ArgoCD goes in server-side (its ApplicationSet CRD does not fit an annotation)" "apply --server-side --force-conflicts -n devops -f -" calls
has "a slow connection gets time for the first download (the controller)" 'controller.repo.server.timeout.seconds":"900"' calls
has "and the download itself" "set env deploy/argocd-repo-server ARGOCD_EXEC_TIMEOUT=15m" calls
sed -n '/^    local try$/,/^}/p' "${PROV}" | sed '1i gitops() { local bs="${W}/bs.sh" argocd_repo_token=""' > "${W}/gitops.sh"
gitops() { rm -f "${W}/n"; printf 'echo x >> "%s/n"; [ "$(wc -l < "%s/n")" -ge %s ]\n' "${W}" "${W}" "$1" > "${W}/bs.sh"
    GITOPS_RETRY_WAIT=0 bash -c 'warn() { echo "WARN $*"; }; . "${W}/gitops.sh"; gitops' > "${W}/out" 2>&1; wc -l < "${W}/n"; }
is "a good install runs once" "$(gitops 1)" 1
is "a failed one is tried again" "$(gitops 2)" 2; no "and then it is fine" "NOT installed" out
is "three times at most" "$(gitops 9)" 3; has "and then it says what is missing" "NOT installed" out

echo "== a site's own settings repository =="
sed -n '/^    local gitops_repo gitops_rev$/,/^}/p' "${PROV}" | sed '1i site() { local bs="${W}/bs2.sh" argocd_repo_token=""' > "${W}/site.sh"
printf 'echo "run ${HUGMESH_GITOPS_REPO:-default} ${HUGMESH_GITOPS_REV:-default}"\n' > "${W}/bs2.sh"
site() { jq -n --arg r "$1" --arg v "$2" '{hugmesh:{gitops:{repo:$r,revision:$v}}}' > "${W}/p.json"
    GITOPS_RETRY_WAIT=0 bash -c 'log() { :; }; warn() { echo "refused"; }; jqm() { jq -r "$1" "${W}/p.json"; }; . "${W}/site.sh"; site' 2>&1; }
is "none given: the published settings" "$(site "" "")" "run default default"
is "the stick's own are used" "$(site https://git.example.org/me/site.git pi-1)" "run https://git.example.org/me/site.git pi-1"
is "an address with a password in it is refused" "$(site https://me:pw@git.example.org/me/site.git main)" refused
is "an address that would break the edit is refused" "$(site 'https://git.example.org/a#b' main)" refused
is "so is such a branch" "$(site https://git.example.org/me/site.git 'a#b')" refused

echo "== a site with its own domain gets the images too =="
# the real lines of each builder, run on an empty image
fb() { rm -rf "${W}/sr"; sed -n '/^ *mkdir -p .*certs\.d\/registry\.hugmesh\.net"$/,/^ *fi$/p' "${REPO}/$1" > "${W}/fb.sh"
    CLUSTER_DOMAIN="$2" SYSROOT="${W}/sr" _s="${W}/sr" SHARED_SPECS="${REPO}/specs" _sh="${REPO}/specs" bash -eu "${W}/fb.sh" 2>&1
    (cd "${W}/sr/etc/containerd/certs.d" && ls | xargs); }
for b in build-rpi5-stage4.sh build-x86-host-stage4.sh scripts/_node-role-lib.sh; do
    is "${b}: the default domain has one rule" "$(fb "${b}" hugmesh.net)" registry.hugmesh.net
    is "${b}: another domain has its own as well" "$(fb "${b}" site.example)" "registry.hugmesh.net registry.site.example"
    is "${b}: that site's registry first, then GitHub" "$(grep -oE 'https://[^"]+' "${W}/sr/etc/containerd/certs.d/registry.site.example/hosts.toml" | uniq | xargs)" "https://registry.site.example https://ghcr.io"
done

echo "== the site's own images reach a Pi =="
is "a volume on a busy Pi gets ten minutes" "$(sed -n 's/^ *"cmdTimeoutSeconds": *//p' "${REPO}/specs/cluster/manifests/local-path/local-path.yaml")" 600
H="${REPO}/specs/etc/containerd/certs.d/registry.hugmesh.net/hosts.toml"
is "a node asks the mesh's registry first, then GitHub" "$(sed -n 's/^\[host\."\(.*\)"\]$/\1/p' "${H}" | xargs)" "https://registry.hugmesh.net https://ghcr.io"
for b in build-rpi5-stage4.sh build-x86-host-stage4.sh scripts/_node-role-lib.sh; do
    if grep -E '^ *cp "\$\{(SHARED_SPECS|_sh)\}/etc/containerd/certs\.d/registry\.hugmesh\.net/hosts\.toml" ' "${REPO}/${b}" >/dev/null; then ok "${b} installs that setting"; else bad "${b} does not install ${H##*/}"; fi
done
if grep -F 'newName: registry.hugmesh.net/hugmesh/hugmesh-host-shell,' "${REPO}/specs/cluster/manifests/frontend/kustomization.yaml" >/dev/null; then ok "the front page is asked for under the name it is published as"; else bad "the front page image name is not the published one"; fi
is "the gateways ask for the tag that is published" "$(sed -n 's/^  tag: *\([a-z]*\).*/\1/p' "${REPO}/specs/cluster/charts/hugmesh-gateway/values.yaml")" main
for f in specs/cluster/apps/03a-harbor.yaml templates/apps/03a-harbor.yaml.hbs; do
    is "${f}: all six Harbor parts wait for an x86_64 node" "$(grep -cE '^ +(portal|core|jobservice|registry|database|redis): .*nodeSelector: \{ kubernetes.io/arch: amd64 \}' "${REPO}/${f}")" 6
done

echo "== volumes can be created =="
lp() { python3 - "${REPO}/specs/cluster/manifests/local-path/local-path.yaml" "$1" <<'PY'
import sys, yaml
d = {(x["kind"], x["metadata"]["name"]): x for x in yaml.safe_load_all(open(sys.argv[1])) if x}
n = "local-path-provisioner"; pod = d["DaemonSet", n]["spec"]["template"]["spec"]
sa = pod["serviceAccountName"]
if sys.argv[2] == "rights":   # in its own namespace, for the account the pod runs as
    b, r = d["RoleBinding", n], d["Role", n]
    assert b["roleRef"]["name"] == n and b["roleRef"]["kind"] == "Role"
    assert b["subjects"] == [{"kind": "ServiceAccount", "name": sa, "namespace": b["metadata"]["namespace"]}]
    assert {x["metadata"]["namespace"] for x in (b, r)} == {d["DaemonSet", n]["metadata"]["namespace"]}
    print(" ".join(sorted(v for x in r["rules"] if x["resources"] == ["pods"] for v in x["verbs"])))
else:
    e = {x["name"]: x for x in pod["containers"][0]["env"]}
    print(e["SERVICE_ACCOUNT_NAME"]["valueFrom"]["fieldRef"]["fieldPath"])
PY
}
is "the storage service may make and remove its helper pods" "$(lp rights 2>&1 | tail -1)" "create delete"
is "and they run as an account that exists" "$(lp account 2>&1 | tail -1)" "spec.serviceAccountName"

echo "== the kernel's name reads as a version =="
B="${REPO}/build-rpi5-stage4.sh"; sed -n '/^kernel_release_fix() {/,/^}/p' "${B}" > "${W}/kr.sh"; mkdir -p "${W}/linux"
kr() { printf 'VERSION = 6\nPATCHLEVEL = 18\nSUBLEVEL = 65\n%s\nNAME = a_b\n' "$1" > "${W}/linux/Makefile"
    bash -c '. "$1"; kernel_release_fix "$2"' _ "${W}/kr.sh" "${W}/linux" && sed -n '4,5p' "${W}/linux/Makefile" | tr '\n' '|' || echo refused; }
is "Gentoo's underscore becomes a dash" "$(kr 'EXTRAVERSION = _p20261127-raspberrypi')" "EXTRAVERSION = -p20261127-raspberrypi|NAME = a_b|"
is "a plain release is left alone" "$(kr 'EXTRAVERSION =')" "EXTRAVERSION =|NAME = a_b|"
is "a name that is no suffix is refused" "$(kr 'EXTRAVERSION = rpi')" "refused"
is "it runs before the kernel is compiled" "$(grep -nE '^ +kernel_release_fix \.|^ +Image modules dtbs' "${B}" | sed 's/^[0-9]*: *//; s/ .*//' | tr '\n' ' ')" "kernel_release_fix Image "

echo "== sign-in setup while Casdoor is out of service for a moment =="
( cd "${REPO}" && python3 - ) > "${W}/out" 2>&1 <<'PY'
# the real call() from the manifest: refused twice, then answered; a second script gets a 500
import yaml,re,sys,socket,threading,http.server,time as T,textwrap
src=next(v for d in yaml.safe_load_all(open('specs/cluster/manifests/casdoor/init-job.yaml')) if d and d.get('kind')=='ConfigMap' for v in d['data'].values() if 'def call(' in v)
s=socket.socket(); s.bind(('127.0.0.1',0)); port=s.getsockname()[1]; s.close()
m=re.search(r'class CasdoorError.*?\n(?=def call\()',src,re.S); c=src[src.index('def call('):]; c=c[:re.search(r'\n(?=\S)',c).start()]
import json,urllib.request,urllib.parse,urllib.error
n=[]; 
class time:
    sleep=staticmethod(lambda x:(n.append(x), start() if len(n)==2 else None))
hits=[]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        hits.append(1); self.send_response(500 if 'bad' in self.path else 200); self.end_headers(); self.wfile.write(b'{"status":"ok","data":1}')
    def log_message(self,*a): pass
def start(): threading.Thread(target=http.server.HTTPServer(('127.0.0.1',port),H).serve_forever,daemon=True).start(); T.sleep(.3)
g=dict(json=json,urllib=urllib,time=time,BASE=f'http://127.0.0.1:{port}',opener=urllib.request.build_opener()); exec(m[0]+c,g)
g['call']('/x'); print('answered after', len(n), 'waits')
try: g['call']('/bad')
except Exception as e: print('500 raised at once:',e,'requests',len(hits),'waits',len(n))
g['BASE']='http://127.0.0.1:1'; n.clear(); n.extend([0]*5)
try: g['call']('/x')
except Exception as e: print('gives up:',e,'after',len(n)-5,'waits')
PY
has "waits while the connection is refused" "answered after 2 waits" out
has "never repeats a request that arrived" "500 raised at once: GET /bad: HTTP 500 requests 2 waits 2" out
has "gives up in the end" "Connection refused after 24 waits" out

echo "== provision_calico =="
sed -n '/^provision_calico() {/,/^}/p' "${PROV}" | sed "s#/var/lib/hugmesh/cluster/bootstrap#${W}#; s#/etc/kubernetes/admin.conf#${W}/admin.conf#g" > "${W}/fn.sh"
: > "${W}/admin.conf"
pc() { : > "${W}/calls"; printf 'exit %s\n' "$1" > "${W}/install-cni.sh"
    PATH="${W}/bin:${PATH}" bash -c 'set -uo pipefail; log() { echo "$*"; }; warn() { echo "WARN $*"; }; have() { command -v "$1" >/dev/null; }
        jqm() { echo true; }; . "${W}/fn.sh"; provision_calico' > "${W}/out" 2>&1; }
pc 0; has "applies the Installation" "apply -f -" calls
has "reserves CPU for its operator" "set resources deploy/tigera-operator --requests=cpu=100m" calls
want='{"cpu":"250m","memory":"128Mi"}'
node_cpu() { python3 -c 'import json,sys,yaml
i=yaml.safe_load(sys.stdin); i=i.get("installation",i.get("spec")); print(json.dumps(i["calicoNodeDaemonSet"]["spec"]["template"]["spec"]["containers"][0]["resources"]["requests"],separators=(",",":")))'; }
is "the pod network has reserved CPU at first boot" "$(sed -n '/^apiVersion: operator/,/^EOF/p' "${W}/fn.sh" | sed '/^EOF/d; s/\${[a-z]*}/x/' | node_cpu 2>&1 | tail -1)" "${want}"
is "and ArgoCD does not take it away" "$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["spec"]["source"]["helm"]["values"])' "${REPO}/specs/cluster/apps/01-calico.yaml" | node_cpu 2>&1 | tail -1)" "${want}"
pc 3; no "leaves another network alone" "apply -f -" calls
pc 1; has "a failed install is said out loud" "WARN Calico operator install failed" out

echo "== a backup server that does not answer =="
sed -n '/^provision_backup() {/,/^}/p' "${PROV}" | sed "s#/etc/#${W}/etc/#g; s#/usr/local/#${W}/usr/local/#g" > "${W}/bk.sh"
mkdir -p "${W}/etc"; : > "${W}/etc/fstab"; printf '#!/bin/sh\necho "$*" >> "${W}/mounts"\nexec sleep 30\n' > "${W}/bin/mount"; chmod +x "${W}/bin/mount"
jq -n --arg w "${W}" '{backup:{enabled:true, nfs:{server:"10.0.0.5",export:"/e",mountpoint:($w+"/nfs")}, cifs:{unc:"//nas/x",mountpoint:($w+"/cifs")}}}' > "${W}/m.json"
s0="${SECONDS}"
PATH="${W}/bin:${PATH}" BACKUP_MOUNT_WAIT=1 MANIFEST="${W}/m.json" BASE="${W}" bash -c 'set -uo pipefail; log() { echo "$*"; }; warn() { echo "WARN $*"; }
    jqm() { jq -r "$1" "${MANIFEST}"; }; jqe() { jq -e "$1" "${MANIFEST}" >/dev/null; }; . "${W}/bk.sh"; provision_backup' > "${W}/out" 2>&1
is "both shares were tried" "$(wc -l < "${W}/mounts")" 2
[ $((SECONDS - s0)) -lt 15 ] && ok "first boot goes on" || bad "first boot waited $((SECONDS - s0))s"
has "the NFS share is left for later" "NFS mount ${W}/nfs deferred" out
has "the CIFS share too" "CIFS mount ${W}/cifs deferred" out
is "and neither is mounted at boot, where it would delay sshd" "$(awk '$4 ~ /(^|,)noauto(,|$)/' "${W}/etc/fstab" | wc -l)" 2

echo "== backups go to the share, or say so =="
sed "s#/etc/hugmesh/backup.json#${W}/b.json#g" "${REPO}/specs/usr/local/sbin/hugmesh-backup" > "${W}/backup.sh"
grep -F "${W}/b.json" "${W}/backup.sh" >/dev/null && ok "drives the real script" || bad "the backup script no longer reads /etc/hugmesh/backup.json"
jq -n --arg w "${W}" '{targets:["local","nfs"], local:{path:($w+"/loc")}, nfs:{mountpoint:($w+"/share")}}' > "${W}/b.json"
printf '#!/bin/sh\nexit 1\n' > "${W}/bin/mount"; mkdir -p "${W}/share"
bk() { printf '#!/bin/sh\nexit %s\n' "$1" > "${W}/bin/mountpoint"; chmod +x "${W}/bin/mountpoint"; PATH="${W}/bin:${PATH}" bash "${W}/backup.sh" > "${W}/out" 2>&1; }
bk 1; has "a share that is not mounted is reported" "FAILED: target nfs" out
[ ! -e "${W}/share/hugmesh" ] && ok "and nothing is written in its place" || bad "wrote to the unmounted folder"
[ -d "${W}/loc" ] && ok "the local copy still happens" || bad "the local target was dropped"
bk 0; [ -d "${W}/share/hugmesh" ] && ok "a mounted share is used" || bad "a mounted share was not used"
rm -f "${W}/bin/mount" "${W}/bin/mountpoint"

echo "== where ArgoCD runs =="
boot ARGOCD_REPO_PUBLIC=1; no "Pis only: not pinned to a machine that is not there" "patch Deployment" calls
boot ARGOCD_REPO_PUBLIC=1 S_ARCH="arm64 amd64"; has "with an x86 node: pinned to it" "patch Deployment argocd-server" calls
boot ARGOCD_REPO_PUBLIC=1 S_NODES_FAIL=1; has "unknown: pinned, as before" "patch Deployment argocd-server" calls
boot ARGOCD_REPO_PUBLIC=1 ARGOCD_NODE_ARCH=amd64; has "the operator's choice wins (amd64)" "patch Deployment argocd-server" calls
boot ARGOCD_REPO_PUBLIC=1 S_ARCH=amd64 ARGOCD_NODE_ARCH=any; no "the operator's choice wins (any)" "patch Deployment" calls
boot ARGOCD_NODE_ARCH=arm; is "an unknown choice is refused" "$?" 1

echo "== the repository credential =="
boot S_PUBLIC=1; has "a public repository needs no token" "readable by anyone" out
no "and gets no credential" "create secret generic hugmesh-generator-repo" calls
boot; is "a private one without a token still stops" "$?" 1
has "and says why" "ARGOCD_REPO_TOKEN not set" out
boot S_PUBLIC=1 ARGOCD_REPO_TOKEN=dummy; has "a given token is used" "create secret generic hugmesh-generator-repo" calls
no "without asking the server" "info/refs" calls

echo "== the private network's server keeps one address =="
{ for f in ipv4_literal resolve_lan_ip resolve_pki_lan_ip resolve_endpoint; do sed -n "/^${f}() {/,/^}/p" "${PROV}"; done; } | sed "s#/etc/hugmesh#${W}/none#g" > "${W}/ep.sh"
ep() { S_ADDRS="$2" bash -c 'jqm() { [ "$1" = ".mesh.pki_lan_ip // \"\"" ] && echo "'"$1"'"; }; mesh_control_active() { false; }; mesh_control_blocked() { false; }; warn() { :; }
    ip() { case "$*" in *route*) echo "1.1.1.1 via 192.168.31.2 dev eth0 src 192.168.31.17 uid 0" ;; *) for a in ${S_ADDRS}; do echo "2: eth0 inet ${a}/24 scope global eth0"; done ;; esac; }
    . "${W}/ep.sh"; resolve_endpoint'; }
is "the fixed address, not the router's" "$(ep 10.213.77.10 "192.168.31.17 10.213.77.10")" https://10.213.77.10:8080
is "not one this node does not hold" "$(ep 10.213.77.10 "192.168.31.17 10.213.77.101")" https://192.168.31.17:8080
is "as before without one" "$(ep "" "192.168.31.17")" https://192.168.31.17:8080

echo "== a lost connection stops no service =="
D="${REPO}/specs/etc/NetworkManager/dispatcher.d/10-openrc-status"
sed "s#/run/openrc/softlevel#${W}/softlevel#" "${D}" > "${W}/disp"; : > "${W}/softlevel"
printf '#!/bin/sh\n[ "$2" = status ] && { echo " * status: ${S_NM}"; exit; }\necho "$* background=${IN_BACKGROUND:-}" >> "${W}/calls"\n' > "${W}/bin/rc-service"
printf '#!/bin/sh\nexit ${S_OFFLINE:-0}\n' > "${W}/bin/nm-online"; chmod +x "${W}/bin/rc-service" "${W}/bin/nm-online"
disp() { : > "${W}/calls"; env PATH="${W}/bin:${PATH}" "${@:2}" sh "${W}/disp" eth0 "$1"; cat "${W}/calls"; }
for e in down pre-sleep connectivity-change; do is "${e}: OpenRC is told nothing" "$(disp "${e}" S_NM=started S_OFFLINE=1)" ""; done
is "the first connection after boot starts what waits for it" "$(disp up S_NM=inactive)" "NetworkManager start background=YES"
is "a second one changes nothing" "$(disp up S_NM=started)" ""
is "not before the network is really there" "$(disp up S_NM=starting S_OFFLINE=1)" ""
rm -f "${W}/bin/rc-service" "${W}/bin/nm-online"
[ -x "${D}" ] && ok "the script is executable (NetworkManager skips it otherwise)" || bad "not executable"
is "every image builder installs it" "$(grep -lE '^install -Dm0755 "\$\{SHARED_SPECS\}/etc/NetworkManager/dispatcher.d/10-openrc-status"' "${REPO}"/build-*-stage4.sh | wc -l)" "$(ls "${REPO}"/build-*-stage4.sh | wc -l)"
is "containerd counts as started once it answers" "$(sh -c 'ewaitfile() { echo "$2"; }; ewarn() { :; }; depend() { :; }; . "$1"; start_post' _ "${REPO}/specs/etc/init.d/containerd")" /run/containerd/containerd.sock

echo "== the control plane carries the label its services select =="
sed -n '/^_label_control_plane() {/,/^}/p' "${PROV}" > "${W}/label.sh"
label() { S_ROLE="$1" bash -c 'jqm() { echo "${S_ROLE}"; }; log() { :; }; hostname() { echo n1; }; kubectl() { echo "$*"; }; . "${W}/label.sh"; _label_control_plane'; }
is "a pki node" "$(label pki | grep -c 'hugmesh.net/pki=true')" 1
is "not another role" "$(label backend | grep -c 'hugmesh.net/pki=true')" 0
[ "$(grep -rlE 'hugmesh\.net/pki: *"?true' "${REPO}/specs/cluster" | wc -l)" -gt 0 ] && ok "and manifests do select it" || bad "nothing selects hugmesh.net/pki any more"

is "and the sample hook on every KEYS stick leaves the labels alone" "$(grep -c '^[^#]*kubectl.* label ' "${REPO}/keys-template/secrets/post-provision.sh")" 0

echo "== a busy control plane keeps its controllers =="
for f in specs/etc/kubernetes keys-template/kubernetes; do
    is "${f}: both get a minute to renew their lease" "$(python3 -c 'import sys, yaml
c = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ClusterConfiguration")
print(*[{a["name"]: a["value"] for a in c[k]["extraArgs"]}["leader-elect-lease-duration"] for k in ("controllerManager", "scheduler")])' "${REPO}/${f}/kubeadm-config.yaml")" "60s 60s"
done

echo "== headscale starts without a sign-in secret =="
sed -n '/^headscale_oidc_needs_secret() {/,/^}/p' "${PROV}" > "${W}/oidc.sh"
oidc() { sed "s#/var/lib/headscale/oidc_client_secret#${W}/secret#" "${REPO}/keys-template/headscale/config.yaml" > "${W}/hs.yaml"; [ -z "${1:-}" ] || cat "$1" >> "${W}/hs.yaml"; cp "${W}/hs.yaml" "${W}/hs.before"
    bash -c 'warn() { echo "WARN $*"; }; . "${W}/oidc.sh"; headscale_oidc_needs_secret "${W}/hs.yaml"' > "${W}/out" 2>&1; }
keys() { python3 -c 'import sys, yaml; print(" ".join(sorted(yaml.safe_load(open(sys.argv[1])))))' "$1"; }
printf 'after_oidc:\n  kept: true\n' > "${W}/tail"
rm -f "${W}/secret"; oidc "${W}/tail"
is "only the oidc block goes" "$(keys "${W}/hs.yaml")" "$(keys "${W}/hs.before" | sed 's/\<oidc \?//')"
is "what follows it is whole" "$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["after_oidc"])' "${W}/hs.yaml")" "{'kept': True}"
has "and it says so" "WARN headscale: no sign-in secret" out
echo s > "${W}/secret"; oidc
cmp -s "${W}/hs.yaml" "${W}/hs.before" && ok "with the secret nothing changes" || bad "changed a config that has its secret"

echo "== someone can administer the node =="
ssh-keygen -q -t ed25519 -N '' -f "${W}/k"
for r in pki backend frontend host; do NONINTERACTIVE=1 bash "${REPO}/scripts/gen-provision-keys.sh" --random -r "${r}" --test-admin helper:"${W}/k.pub" -o "${W}/st-${r}" > "${W}/st-${r}.log" 2>&1 & done; wait
is "a stick does not point at the template's example backup shares" "$(jq -c '[.backup.nfs, .backup.cifs, .backup.targets, .backup.local.path]' "${W}/st-pki/provision.json")" '[null,null,["local"],"/mnt/data/backups"]'
# The real first-boot decision, on the real stick.
sed -n '/^desktop_governance_governed() {/,/^}/p' "${PROV}" | sed "s#/etc/hugmesh#${W}/none#" > "${W}/gov.sh"
gov() { BASE="${W}/st-$1" bash -c '. "${W}/gov.sh"; desktop_governance_governed && echo desktop || echo node'; }
for r in pki backend frontend; do
    is "${r}: a cluster node, not a governed desktop" "$(gov "${r}")" node
    is "${r}: the test administrator's sudo is on the stick" "$(jq -r '.users[] | select(.name=="helper") | "\(.sudo) \(.sudo_nopasswd)"' "${W}/st-${r}/users.json")" "true true"
done
is "pki: the administrator has sudo, with a password" "$(jq -r '.users[] | select(.name=="admin") | "\(.sudo) \(.sudo_nopasswd)"' "${W}/st-pki/users.json")" "true false"
is "host: the desktop files stay" "$(gov host)" desktop

echo "== relabelling while containers run =="
a="$(grep -n 'elif have restorecon; then' "${REPO}/specs/etc/keys-provision/provision.sh" | head -1 | cut -d: -f1)"
b="$(grep -n 'rm -f "${relabel_err}"' "${REPO}/specs/etc/keys-provision/provision.sh" | cut -d: -f1)"
{ echo 'log() { echo "$*"; }; warn() { echo "WARN $*"; }'; echo "restorecon() { printf '%b' \"\${ERR}\" >&2; return \"\${RC}\"; }"
  echo 'f() { local relabel_ok=1;'; sed -n "$((a+1)),${b}p" "${REPO}/specs/etc/keys-provision/provision.sh"; echo 'echo "ok=${relabel_ok}"; }; f'; } > "${W}/relabel.sh"
gone='restorecon: lstat(/x) failed: No such file or directory\n'
is "a clean relabel counts" "$(RC=0 ERR= bash "${W}/relabel.sh" | tail -1)" ok=1
is "files that vanished during it do not spoil it" "$(RC=255 ERR="${gone}${gone}" bash "${W}/relabel.sh" | tail -1)" ok=1
is "any other complaint does" "$(RC=255 ERR="${gone}restorecon: denied /y\n" bash "${W}/relabel.sh" | tail -1)" ok=0
is "and is shown" "$(RC=255 ERR="${gone}restorecon: denied /y\n" bash "${W}/relabel.sh" | grep -c 'WARN.*denied /y')" 1
is "a failure without a reason is a failure" "$(RC=1 ERR= bash "${W}/relabel.sh" | tail -1)" ok=0

echo "== test-pi-bootstrap: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

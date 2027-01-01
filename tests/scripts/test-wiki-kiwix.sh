#!/usr/bin/env bash
# test-wiki-kiwix.sh — static gate for the offline wiki's read path, Tier 3
# (hugmesh-wiki-bff-api#40), in the shape chosen on hugmesh-generator#1607 (2026-12-30): ONE pod
# for every brand, with one kiwix-serve per brand inside it.
#
# kiwix-serve has no sign-in, and the wiki-snapshots volume holds every brand's published
# pages. What keeps one brand's readers out of another brand's pages: each kiwix-serve is
# opened on only its own brand's file (serve.sh), the nginx in front picks the brand from the
# Host by the gateways' own tenancy map, and only the fe-gateway, after the wiki's ROLE_WIKI
# rule, can reach the pod at all. Each check below pins one part of that:
#   [base]      manifests/wiki-kiwix: the snapshots volume read-only, no database login or
#               Secret, no service account token, read-only roots, pinned images, and the
#               snapshot job's node and SELinux category (the volume is ReadWriteOnce and not
#               relabelled).
#   [roles]     the kiwix container runs serve.sh as WIKI_OFFLINE_ROLE=kiwix, the nginx one as
#               door, both from the generated ConfigMap, both with the same APP_TENANCY_HOSTS;
#               only the door has a port, and the Service points at it.
#   [script]    serve.sh here is byte-equal to tests/stack/wiki-offline/serve.sh, which
#               tests/stack/test-wiki-offline-stack.sh runs (host map, one server per brand,
#               a swapped snapshot picked up).
#   [wiki]      the reader comes with the wiki: manifests/wiki-bff-api lists ../wiki-kiwix, and
#               no per-brand ApplicationSet or its ignoreDifferences is left.
#   [netpol]    only the fe-gateway may reach the reader, only wiki-bff its health port, and
#               tier-ingress.yaml does not re-admit the whole namespace to it.
#   [gate]      the fe-gateway's /wiki/** route-access row requires ROLE_WIKI, and no row opens
#               /wiki/offline/** wider.
# Each check is re-run against a corrupted copy and must go red.
#
# Offline: bash + python3 + PyYAML. No cluster, no kubectl, no helm, no network.
# (The gateway route half, which needs helm, is tests/scripts/test-gateway-wiki-offline.sh.)
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 -c 'import yaml' 2>/dev/null || { echo "FAIL python3 yaml (PyYAML) is required"; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wiki-kiwix.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }

# check ROOT -> prints one "name|ok|detail" line per check
check() {
python3 - "$1" <<'PY'
import copy, os, re, sys, yaml
root = sys.argv[1]
def load(p): return [d for d in yaml.safe_load_all(open(os.path.join(root, p))) if d]
out = []
def res(name, cond, detail=""): out.append("%s|%s|%s" % (name, "ok" if cond else "bad", detail))

base = "specs/cluster/manifests/wiki-kiwix"
try:
    kz = load(base + "/kustomization.yaml")[0]
    docs = [d for f in kz["resources"] for d in load(base + "/" + f)]
    dep = next(d for d in docs if d["kind"] == "Deployment")
    svc = next(d for d in docs if d["kind"] == "Service")
    np_ = next(d for d in docs if d["kind"] == "NetworkPolicy")
except Exception as e:
    res("base-load", False, repr(e)); print("\n".join(out)); sys.exit(0)
cron = next(d for d in load("specs/cluster/manifests/wiki-bff-api/wiki-snapshot-cronjob.yaml") if d["kind"] == "CronJob")
cpod = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]
pod = dep["spec"]["template"]["spec"]
cs = {c["name"]: c for c in pod["containers"]}
vols = {v["name"]: v for v in pod.get("volumes", [])}

snap = [(c["name"], m) for c in cs.values() for m in c.get("volumeMounts", [])
        if vols.get(m["name"], {}).get("persistentVolumeClaim", {}).get("claimName") == "wiki-snapshots"]
res("base-readonly", sorted(n for n, _ in snap) == ["door", "kiwix"] and all(m.get("readOnly") is True and not m.get("subPath") for _, m in snap)
    and all(v["persistentVolumeClaim"].get("readOnly") is True for v in vols.values() if "persistentVolumeClaim" in v),
    "both containers mount wiki-snapshots (the door for the download), whole and readOnly, from a readOnly claim")
res("base-no-secret", not any(c.get("envFrom") or any("valueFrom" in e for e in c.get("env", []) or []) for c in cs.values())
    and not any("secret" in v or "projected" in v for v in vols.values()), "no Secret may reach the pod")
res("base-no-token", pod.get("automountServiceAccountToken") is False)
res("base-hardened", pod.get("securityContext", {}).get("runAsNonRoot") is True and all(
    c.get("securityContext", {}).get("readOnlyRootFilesystem") is True
    and c.get("securityContext", {}).get("allowPrivilegeEscalation") is False
    and c.get("securityContext", {}).get("capabilities", {}).get("drop") == ["ALL"] for c in cs.values()))
pins = {i.get("name"): i for i in kz.get("images", [])}
res("base-pin", all(c["image"] in pins and re.fullmatch(r"sha256:[0-9a-f]{64}", pins[c["image"]].get("digest", "") or "")
    and pins[c["image"]].get("newTag") not in (None, "", "latest") for c in cs.values()))
res("base-node", pod.get("nodeSelector") == cpod.get("nodeSelector"),
    "same nodeSelector as the snapshot CronJob (ReadWriteOnce volume)")
res("base-mcs", pod.get("securityContext", {}).get("seLinuxOptions", {}).get("level")
    == cpod.get("securityContext", {}).get("seLinuxOptions", {}).get("level"),
    "same SELinux category as the snapshot CronJob (the local-path PV is not relabelled)")

def env(c): return {e["name"]: e.get("value") for e in c.get("env", []) or []}
gen = [g for g in kz.get("configMapGenerator", []) if g.get("name") == "wiki-kiwix-serve"]
serve_vol = [n for n, v in vols.items() if v.get("configMap", {}).get("name") == "wiki-kiwix-serve"]
def runs_script(c): return (c.get("command") == ["/bin/sh", "/opt/wiki-offline/serve.sh"]
                            and any(m["name"] in serve_vol and m["mountPath"] == "/opt/wiki-offline" for m in c.get("volumeMounts", [])))
res("roles", set(cs) == {"kiwix", "door"} and gen and gen[0].get("files") == ["serve.sh"]
    and cs["kiwix"]["image"] == "ghcr.io/kiwix/kiwix-serve" and cs["door"]["image"] == "nginx"
    and env(cs["kiwix"]).get("WIKI_OFFLINE_ROLE") == "kiwix" and env(cs["door"]).get("WIKI_OFFLINE_ROLE") == "door"
    and all(runs_script(c) for c in cs.values()))
res("roles-same-hosts", "APP_TENANCY_HOSTS" in env(cs["kiwix"]) and env(cs["kiwix"]).get("APP_TENANCY_HOSTS") == env(cs["door"]).get("APP_TENANCY_HOSTS"),
    "both containers must read the same host map, or nginx sends a brand to a server that was never started")
res("roles-one-port", not cs["kiwix"].get("ports") and [p_["containerPort"] for p_ in cs["door"].get("ports", [])] == [8080, 8081]
    and svc["spec"]["ports"] == [{"name": "http", "port": 8080, "targetPort": "http", "protocol": "TCP"},
                                 {"name": "health", "port": 8081, "targetPort": "health", "protocol": "TCP"}]
    and cs["door"].get("readinessProbe", {}).get("httpGet", {}).get("path") == "/healthz")
docker = os.path.join(root, "tests/stack/wiki-offline/serve.sh")
here = os.path.join(root, base, "serve.sh")
res("script-same", os.path.isfile(docker) and os.path.isfile(here) and open(docker, "rb").read() == open(here, "rb").read(),
    "serve.sh must be byte-equal to the Docker mesh's copy")

wkz = load("specs/cluster/manifests/wiki-bff-api/kustomization.yaml")[0]
res("wiki-brings-it", "../wiki-kiwix" in wkz.get("resources", []))
leftover = []
for rootf in ("specs/cluster/app-of-apps.yaml", "specs/cluster/apps/00-app-of-apps-waved.yaml"):
    r = load(rootf)[0]["spec"]
    leftover += [x for x in r.get("ignoreDifferences", []) if x.get("name") == "wiki-kiwix"]
res("wiki-no-appset", not os.path.exists(os.path.join(root, "specs/cluster/apps/34e-wiki-kiwix.yaml")) and leftover == [],
    repr(leftover))

fe = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "hugmesh-frontend"}},
      "podSelector": {"matchLabels": {"app.kubernetes.io/instance": "hugmesh-fe-gateway"}}}
res("netpol", np_["spec"]["podSelector"] == {"matchLabels": {"app": "wiki-kiwix"}}
    and np_["spec"].get("policyTypes") == ["Ingress"]
    and np_["spec"].get("ingress", [None])[0] == {"from": [fe], "ports": [{"protocol": "TCP", "port": 8080}]})
# wiki-bff reads the health port for the admin console, and only that port.
wb = {"podSelector": {"matchLabels": {"app": "hugmesh-wiki-bff-api"}}}
res("netpol-health", np_["spec"].get("ingress", [])[1:] == [{"from": [wb], "ports": [{"protocol": "TCP", "port": 8081}]}],
    "only wiki-bff, only port 8081, beside the fe-gateway's 8080")
tier = [d for d in load("specs/cluster/manifests/networkpolicy/tier-ingress.yaml") if d["metadata"].get("namespace") == "hugmesh-backend"]
excl = set()
for d in tier:
    for e in d["spec"]["podSelector"].get("matchExpressions", []) or []:
        if e.get("key") == "app" and e.get("operator") == "NotIn":
            excl |= set(e.get("values") or [])
res("netpol-tier", "wiki-kiwix" in excl, "tier-ingress must leave app=wiki-kiwix out")

# [gate] route access: /wiki/** on the fe-gateway is ROLE_WIKI, nothing opens /wiki/offline wider
sql = open(os.path.join(root, "specs/cluster/manifests/route-access/initdb/20-schema.sql")).read()
rows = re.findall(r"\(\s*'(hugmesh-fe-gateway)'\s*,\s*'([^']+)'\s*,\s*'([^']+)'\s*,\s*(true|false)\s*\)", sql)
wiki = [(p_, r_) for g, p_, r_, a in rows if p_ == "/wiki/**"]
res("gate-wiki-row", wiki == [("/wiki/**", "ROLE_WIKI")], repr(wiki))
wider = [(p_, r_) for g, p_, r_, a in rows if p_.startswith("/wiki/offline") or p_ in ("/wiki/offline/**",)]
res("gate-no-wider-row", wider == [], repr(wider))
print("\n".join(out))
PY
}

report() {   # report OUTPUT -> PASS/FAIL per line
    while IFS='|' read -r name st detail; do
        [ -n "${name}" ] || continue
        [ "${st}" = ok ] && ok "${name}" || bad "${name} ${detail}"
    done <<< "$1"
}

echo "== the tree as committed =="
report "$(check "${REPO}")"

# ── controls: each corruption must turn its check red ──
echo "== controls: each corruption turns its check red =="
FILES="specs/cluster/manifests/wiki-kiwix specs/cluster/manifests/wiki-bff-api specs/cluster/manifests/networkpolicy specs/cluster/app-of-apps.yaml specs/cluster/apps/00-app-of-apps-waved.yaml specs/cluster/manifests/route-access/initdb/20-schema.sql tests/stack/wiki-offline/serve.sh"
control() {   # control CHECK FILE OLD NEW
    local want="$1" rel="$2" old="$3" new="$4" st="${WORK}/c$((P+F))"
    mkdir -p "${st}"
    for f in ${FILES}; do mkdir -p "${st}/$(dirname "${f}")"; cp -r "${REPO}/${f}" "${st}/${f}"; done
    python3 - "${st}/${rel}" "${old}" "${new}" <<'PY' || { bad "control ${want}: its anchor does not occur exactly once"; return; }
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
if s.count(old) != 1: sys.exit(1)
open(p, "w").write(s.replace(old, new))
PY
    if check "${st}" | grep "^${want}|bad|" >/dev/null; then ok "control ${want} bites"; else bad "control ${want} stayed green"; fi
}
control base-readonly specs/cluster/manifests/wiki-kiwix/deployment.yaml "mountPath: /snapshots, readOnly: true }
            - { name: serve, mountPath: /opt/wiki-offline, readOnly: true }
            - { name: door-tmp" "mountPath: /snapshots }
            - { name: serve, mountPath: /opt/wiki-offline, readOnly: true }
            - { name: door-tmp"
control base-no-token specs/cluster/manifests/wiki-kiwix/deployment.yaml "automountServiceAccountToken: false" "automountServiceAccountToken: true"
control base-mcs specs/cluster/manifests/wiki-kiwix/deployment.yaml 'level: "s0:c98"' 'level: "s0:c99"'
control base-pin specs/cluster/manifests/wiki-kiwix/kustomization.yaml 'newTag: "1.27-alpine", digest: sha256:65645c7bb6a0661892a8b03b89d0743208a18dd2f3f17a54ef4b76fb8e2f2a10 }' 'newTag: "1.27-alpine" }'
control roles specs/cluster/manifests/wiki-kiwix/deployment.yaml '{ name: WIKI_OFFLINE_ROLE, value: "door" }' '{ name: WIKI_OFFLINE_ROLE, value: "all" }'
control roles-same-hosts specs/cluster/manifests/wiki-kiwix/deployment.yaml '            - { name: WIKI_OFFLINE_ROLE, value: "door" }
            - { name: WIKI_OFFLINE_SNAPSHOTS, value: "/snapshots" }
            - { name: APP_TENANCY_HOSTS, value: "" }' '            - { name: WIKI_OFFLINE_ROLE, value: "door" }
            - { name: WIKI_OFFLINE_SNAPSHOTS, value: "/snapshots" }
            - { name: APP_TENANCY_HOSTS, value: "b.example=b" }'
control script-same specs/cluster/manifests/wiki-kiwix/serve.sh 'port_of() { # the loopback port of brand number $1 (0-based)' 'port_of() { # changed'
control wiki-brings-it specs/cluster/manifests/wiki-bff-api/kustomization.yaml "  - ../wiki-kiwix" "  - wiki-snapshot-pvc.yaml"
control netpol specs/cluster/manifests/wiki-kiwix/network-policy.yaml "app.kubernetes.io/instance: hugmesh-fe-gateway" "app.kubernetes.io/instance: hugmesh-be-gateway"
control netpol-health specs/cluster/manifests/wiki-kiwix/network-policy.yaml "        - { protocol: TCP, port: 8081 }" "        - { protocol: TCP, port: 8080 }"
control roles-one-port specs/cluster/manifests/wiki-kiwix/deployment.yaml "    - { name: health, port: 8081, targetPort: health, protocol: TCP }
" ""
control netpol-tier specs/cluster/manifests/networkpolicy/tier-ingress.yaml ", home-bff-db, wiki-kiwix]" ", home-bff-db]"
control gate-wiki-row specs/cluster/manifests/route-access/initdb/20-schema.sql "'/wiki/**',              'ROLE_WIKI'" "'/wiki/**',              'PUBLIC'"
echo
echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

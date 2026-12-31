#!/usr/bin/env bash
# test-wiki-kiwix.sh — static gate for the offline wiki's read path, Tier 3
# (hugmesh-wiki-bff-api#40): one kiwix-serve per brand.
#
# kiwix-serve has no sign-in, and the wiki-snapshots volume holds every brand's
# published pages. What keeps one brand's readers out of another brand's pages is
# that each server can see only its own brand's folder, and that only the fe-gateway,
# after the wiki's ROLE_WIKI rule, can reach a server at all. Each check below pins
# one half of that:
#   [base]      manifests/wiki-kiwix: the snapshots volume read-only, a subPath that is
#               patched per brand, no database login or Secret, no service account
#               token, a read-only root, a pinned image, and the snapshot job's node
#               and SELinux category (the volume is ReadWriteOnce and not relabelled).
#   [reload]    the liveness check restarts the container when current.zim moves.
#   [netpol]    only the fe-gateway may reach it, and tier-ingress.yaml does not
#               re-admit the whole namespace to it.
#   [appset]    apps/34e-wiki-kiwix.yaml: zero elements in git, both roots carry its
#               ignoreDifferences, and the template points each brand's subPath at its
#               domain and puts the brand label on the Deployment's and the Service's
#               selectors (never commonLabels, which would rewrite the NetworkPolicy's
#               fe-gateway selector).
#   [isolation] two brands rendered the way the template patches them: each Service
#               selects only its own brand's pods, and each mounts only its own folder.
#   [gate]      the fe-gateway's /wiki/** route-access row requires ROLE_WIKI, and no
#               row opens /wiki/offline/** wider.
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
c = pod["containers"][0]

vols = {v["name"]: v for v in pod.get("volumes", [])}
snap = [m for m in c.get("volumeMounts", []) if vols.get(m["name"], {}).get("persistentVolumeClaim", {}).get("claimName") == "wiki-snapshots"]
res("base-readonly", len(snap) == 1 and snap[0].get("readOnly") is True
    and vols[snap[0]["name"]]["persistentVolumeClaim"].get("readOnly") is True,
    "the wiki-snapshots mount and claim must both be readOnly")
res("base-subpath", len(snap) == 1 and snap[0].get("subPath") == "__BRAND_DOMAIN__",
    "the base subPath must be the placeholder the ApplicationSet replaces")
envs = c.get("env", []) or []
res("base-no-secret", not c.get("envFrom") and not any("valueFrom" in e for e in envs)
    and not any("secret" in v or "projected" in v for v in vols.values()),
    "no Secret may reach the pod")
res("base-no-token", pod.get("automountServiceAccountToken") is False)
sc = c.get("securityContext", {})
res("base-hardened", sc.get("readOnlyRootFilesystem") is True and sc.get("allowPrivilegeEscalation") is False
    and pod.get("securityContext", {}).get("runAsNonRoot") is True)
img = [i for i in kz.get("images", []) if i.get("name") == c["image"]]
res("base-pin", len(img) == 1 and re.fullmatch(r"sha256:[0-9a-f]{64}", img[0].get("digest", "") or "") is not None
    and img[0].get("newTag") not in (None, "", "latest"))
res("base-node", pod.get("nodeSelector") == cpod.get("nodeSelector"),
    "same nodeSelector as the snapshot CronJob (ReadWriteOnce volume)")
res("base-mcs", pod.get("securityContext", {}).get("seLinuxOptions", {}).get("level")
    == cpod.get("securityContext", {}).get("seLinuxOptions", {}).get("level"),
    "same SELinux category as the snapshot CronJob (the local-path PV is not relabelled)")
probe = " ".join(c.get("livenessProbe", {}).get("exec", {}).get("command", []))
args = " ".join(c.get("args", []) + c.get("command", []))
res("reload", "readlink /data/current.zim" in probe and "/tmp/served" in probe
    and "readlink /data/current.zim > /tmp/served" in args and "exec kiwix-serve" in args
    and "--urlRootLocation=/wiki/offline" in args)

fe = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "hugmesh-frontend"}},
      "podSelector": {"matchLabels": {"app.kubernetes.io/instance": "hugmesh-fe-gateway"}}}
res("netpol", np_["spec"]["podSelector"] == {"matchLabels": {"app": "wiki-kiwix"}}
    and np_["spec"].get("policyTypes") == ["Ingress"]
    and np_["spec"].get("ingress") == [{"from": [fe], "ports": [{"protocol": "TCP", "port": 8080}]}])
tier = [d for d in load("specs/cluster/manifests/networkpolicy/tier-ingress.yaml") if d["metadata"].get("namespace") == "hugmesh-backend"]
excl = set()
for d in tier:
    for e in d["spec"]["podSelector"].get("matchExpressions", []) or []:
        if e.get("key") == "app" and e.get("operator") == "NotIn":
            excl |= set(e.get("values") or [])
res("netpol-tier", "wiki-kiwix" in excl, "tier-ingress must leave app=wiki-kiwix out")

aset = load("specs/cluster/apps/34e-wiki-kiwix.yaml")[0]
res("appset-scaffold", aset["spec"]["generators"][0]["list"].get("elements") == [])
for rootf in ("specs/cluster/app-of-apps.yaml", "specs/cluster/apps/00-app-of-apps-waved.yaml"):
    r = load(rootf)[0]["spec"]
    has = any(x.get("kind") == "ApplicationSet" and x.get("name") == "wiki-kiwix"
              and "/spec/generators/0/list/elements" in (x.get("jsonPointers") or []) for x in r.get("ignoreDifferences", []))
    res("appset-keystone:" + os.path.basename(rootf), has and "RespectIgnoreDifferences=true" in r.get("syncPolicy", {}).get("syncOptions", []))
tpl = aset["spec"]["template"]["spec"]["source"]
res("appset-path", tpl.get("path") == base and tpl.get("repoURL") == "https://github.com/hugmesh/hugmesh-generator.git"
    and tpl.get("targetRevision") == "main")
kus = tpl.get("kustomize", {})
res("appset-no-commonlabels", "commonLabels" not in kus and "labels" not in kus)

# [isolation] apply the template's patches for two brands, the way ArgoCD would
def render(slug, domain):
    def sub(x): return x.replace("{{ .slug }}", slug).replace("{{ .domain }}", domain)
    objs = copy.deepcopy(docs)
    for p in kus.get("patches", []):
        t = p["target"]
        for o in objs:
            if o["kind"] != t.get("kind") or o["metadata"]["name"] != t.get("name"):
                continue
            for op in yaml.safe_load(sub(p["patch"])):
                parts = [s.replace("~1", "/").replace("~0", "~") for s in op["path"].split("/")[1:]]
                cur = o
                for k in parts[:-1]:
                    cur = cur[int(k)] if isinstance(cur, list) else cur.setdefault(k, {})
                last = parts[-1]
                if isinstance(cur, list): cur[int(last)] = op["value"]
                else: cur[last] = op["value"]
    sfx = sub(kus.get("nameSuffix", ""))
    for o in objs: o["metadata"]["name"] += sfx
    return objs
try:
    A = render("alpha", "alpha.example"); B = render("beta", "beta.example")
    def pods(objs):
        d = next(o for o in objs if o["kind"] == "Deployment")
        return d["spec"]["template"]["metadata"]["labels"], d
    def sel(objs): return next(o for o in objs if o["kind"] == "Service")["spec"]["selector"]
    def selects(s, labels): return all(labels.get(k) == v for k, v in s.items())
    la, da = pods(A); lb, db = pods(B)
    sa, sb = sel(A), sel(B)
    res("isolation-service", selects(sa, la) and not selects(sa, lb) and selects(sb, lb) and not selects(sb, la),
        "each brand's Service must select its own pods and never the other brand's")
    dsa = da["spec"]["selector"]["matchLabels"]; dsb = db["spec"]["selector"]["matchLabels"]
    res("isolation-deployment", selects(dsa, la) and not selects(dsa, lb) and selects(dsb, lb) and not selects(dsb, la))
    ma = da["spec"]["template"]["spec"]["containers"][0]["volumeMounts"][0]
    mb = db["spec"]["template"]["spec"]["containers"][0]["volumeMounts"][0]
    res("isolation-folder", ma.get("subPath") == "alpha.example" and mb.get("subPath") == "beta.example"
        and ma.get("readOnly") is True and mb.get("readOnly") is True)
    res("isolation-names", next(o for o in A if o["kind"] == "Service")["metadata"]["name"] == "wiki-kiwix-alpha")
except Exception as e:
    res("isolation", False, repr(e))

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
FILES="specs/cluster/manifests/wiki-kiwix specs/cluster/manifests/wiki-bff-api specs/cluster/manifests/networkpolicy specs/cluster/apps/34e-wiki-kiwix.yaml specs/cluster/app-of-apps.yaml specs/cluster/apps/00-app-of-apps-waved.yaml specs/cluster/manifests/route-access/initdb/20-schema.sql"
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
control base-readonly specs/cluster/manifests/wiki-kiwix/deployment.yaml "subPath: __BRAND_DOMAIN__, readOnly: true" "subPath: __BRAND_DOMAIN__"
control base-no-token specs/cluster/manifests/wiki-kiwix/deployment.yaml "automountServiceAccountToken: false" "automountServiceAccountToken: true"
control base-mcs specs/cluster/manifests/wiki-kiwix/deployment.yaml 'level: "s0:c98"' 'level: "s0:c99"'
control reload specs/cluster/manifests/wiki-kiwix/deployment.yaml "readlink /data/current.zim > /tmp/served" "true"
control netpol specs/cluster/manifests/wiki-kiwix/network-policy.yaml "app.kubernetes.io/instance: hugmesh-fe-gateway" "app.kubernetes.io/instance: hugmesh-be-gateway"
control netpol-tier specs/cluster/manifests/networkpolicy/tier-ingress.yaml ", home-bff-db, wiki-kiwix]" ", home-bff-db]"
control appset-scaffold specs/cluster/apps/34e-wiki-kiwix.yaml "elements: []" "elements: [{slug: a, domain: a.example}]"
control isolation-service specs/cluster/apps/34e-wiki-kiwix.yaml "path: /spec/selector/hugmesh.net~1domain" "path: /metadata/labels/hugmesh.net~1domain"
control isolation-folder specs/cluster/apps/34e-wiki-kiwix.yaml 'value: "{{ .domain }}"
                - op: add
                  path: /spec/selector/matchLabels' 'value: "shared"
                - op: add
                  path: /spec/selector/matchLabels'
control gate-wiki-row specs/cluster/manifests/route-access/initdb/20-schema.sql "'/wiki/**',              'ROLE_WIKI'" "'/wiki/**',              'PUBLIC'"

echo
echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

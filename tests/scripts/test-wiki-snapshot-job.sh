#!/usr/bin/env bash
# test-wiki-snapshot-job.sh — the wiki's offline snapshot job (hugmesh-wiki-bff-api#39)
# agrees with itself across the places it lives:
#   * manifests/wiki-bff-api/wiki-snapshot-cronjob.yaml — the nightly job;
#   * manifests/wiki-bff-api/wiki-snapshot-db-role-job.yaml — the PostSync Job that keeps
#     the job's READ-ONLY database login in place;
#   * manifests/wiki-bff-api/wiki-snapshot-pvc.yaml + kustomization.yaml;
#   * manifests/external-secrets/secretstore.yaml + scripts/gen-cluster-secrets.sh — the
#     login's password;
#   * manifests/networkpolicy/db-ingress.yaml — wiki-bff-db admits both pods.
# Every check is a value that, if it drifted on one side only, would leave the job unable
# to log in, able to write, holding the owner's password, or writing nowhere.
#
# Offline; no cluster. Needs python3 + PyYAML.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

echo "== wiki snapshot job wiring =="
command -v python3 >/dev/null 2>&1 || { echo "::error:: python3 required"; exit 1; }
python3 -c 'import yaml' 2>/dev/null || { echo "::error:: pyyaml required"; exit 1; }

OUT="$(python3 - "${REPO}" <<'PY'
import os, re, sys, yaml
repo = sys.argv[1]
M = os.path.join(repo, "specs", "cluster", "manifests")
res = []
def chk(c, msg): res.append(("PASS" if c else "FAIL", msg))
def docs(*p):
    path = os.path.join(M, *p)
    return [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if d]
def one(ds, kind, name):
    m = [d for d in ds if d.get("kind") == kind and (d.get("metadata") or {}).get("name") == name]
    return m[0] if len(m) == 1 else None
def env_of(c):
    return {e["name"]: e for e in c.get("env", [])}
def secret_of(e):
    return ((e or {}).get("valueFrom") or {}).get("secretKeyRef") or {}

kz = yaml.safe_load(open(os.path.join(M, "wiki-bff-api", "kustomization.yaml"), encoding="utf-8"))
resources = kz.get("resources") or []
for f in ("wiki-snapshot-pvc.yaml", "wiki-snapshot-cronjob.yaml", "wiki-snapshot-db-role-job.yaml"):
    chk(f in resources, "wiki-bff-api kustomization lists %s" % f)

cj = one(docs("wiki-bff-api", "wiki-snapshot-cronjob.yaml"), "CronJob", "wiki-snapshot")
job = one(docs("wiki-bff-api", "wiki-snapshot-db-role-job.yaml"), "Job", "wiki-snapshot-db-role")
pvc = one(docs("wiki-bff-api", "wiki-snapshot-pvc.yaml"), "PersistentVolumeClaim", "wiki-snapshots")
chk(cj is not None, "CronJob wiki-snapshot exists exactly once")
chk(job is not None, "Job wiki-snapshot-db-role exists exactly once")
chk(pvc is not None, "PVC wiki-snapshots exists exactly once")
if not (cj and job and pvc):
    for r in res: print("%s %s" % r)
    sys.exit(0)

spec = cj["spec"]
pod = spec["jobTemplate"]["spec"]["template"]["spec"]
c = pod["containers"][0]
env = env_of(c)
chk(len((spec.get("schedule") or "").split()) == 5, "CronJob schedule has five fields")
# hugmesh-generator#1607: the job looks for due brands every ten minutes; the no-plan
# fallback (run_snapshots.fallback_due) relies on exactly one run starting in each hour's
# first ten minutes.
chk(spec.get("schedule") == "*/10 * * * *", "CronJob starts every ten minutes (got %r)" % spec.get("schedule"))
fb = (env.get("WIKI_SNAPSHOT_FALLBACK_HOUR") or {}).get("value", "")
chk(fb.isdigit() and 0 <= int(fb) <= 23, "WIKI_SNAPSHOT_FALLBACK_HOUR is an hour, 0 to 23 (got %r)" % fb)
# #1607 item 4: the job keeps the snapshots volume under a size cap smaller than the volume,
# and the wiki BFF shows the same cap on the admin console.
cap = (env.get("WIKI_SNAPSHOT_MAX_BYTES") or {}).get("value", "")
want = ((pvc.get("spec") or {}).get("resources") or {}).get("requests", {}).get("storage", "")
vol = int(want[:-2]) * 1024 ** 3 if want.endswith("Gi") and want[:-2].isdigit() else 0
chk(cap.isdigit() and 0 < int(cap) < vol,
    "WIKI_SNAPSHOT_MAX_BYTES is a cap under the %s volume (got %r)" % (want, cap))
bff = [d for d in docs("wiki-bff-api", "deployment.yaml") if d.get("kind") == "Deployment"]
bff_env = env_of(bff[0]["spec"]["template"]["spec"]["containers"][0]) if len(bff) == 1 else {}
chk((bff_env.get("APP_WIKI_OFFLINE_SIZE_CAP_BYTES") or {}).get("value") == cap,
    "wiki-bff shows the CronJob's size cap (APP_WIKI_OFFLINE_SIZE_CAP_BYTES = %r)" % cap)
chk(spec.get("concurrencyPolicy") == "Forbid", "CronJob never runs two snapshots at once (Forbid)")
chk(spec["jobTemplate"]["spec"].get("backoffLimit") == 0, "a failed run is not retried at once (backoffLimit 0)")

# The image is the one hugmesh-wiki-bff-api's CI pushes, and it can be pulled.
imgs = {i["name"]: i for i in kz.get("images") or []}
img = imgs.get(c.get("image"))
chk(img is not None and img.get("newName") == "registry.hugmesh.net/hugmesh/hugmesh-wiki-bff-api/snapshot",
    "image %s is rewritten to wiki-bff-api's snapshot image" % c.get("image"))
patched = [p for p in kz.get("patches") or []
           if (p.get("target") or {}).get("kind") == "CronJob" and (p.get("target") or {}).get("name") == "wiki-snapshot"
           and "/spec/jobTemplate/spec/template/spec/imagePullSecrets" in (p.get("patch") or "")
           and "harbor-registry" in (p.get("patch") or "")]
chk(len(patched) == 1, "the CronJob gets the harbor-registry pull secret")

# Log-in: the read-only role, with its own password; never the owner's or the app's.
user = (env.get("PGUSER") or {}).get("value")
chk(user == "wikibff_snapshot", "CronJob logs in as wikibff_snapshot (got %r)" % user)
sec = secret_of(env.get("PGPASSWORD"))
chk(sec.get("name") == "wiki-bff-db-snapshot-auth" and sec.get("key") == "password",
    "CronJob password comes from wiki-bff-db-snapshot-auth/password")
cj_text = yaml.safe_dump(cj)
for forbidden in ("wiki-bff-db-auth", "wiki-bff-db-app-auth"):
    chk(forbidden not in cj_text, "CronJob never mounts %s" % forbidden)
chk((env.get("PGHOST") or {}).get("value", "").startswith("wiki-bff-db."), "CronJob talks to wiki-bff-db")

# Storage: the job writes where it mounts the volume, and scratch goes to an emptyDir.
mounts = {m["name"]: m["mountPath"] for m in c.get("volumeMounts", [])}
vols = {v["name"]: v for v in pod.get("volumes", [])}
snap_vol = [n for n, v in vols.items() if (v.get("persistentVolumeClaim") or {}).get("claimName") == "wiki-snapshots"]
chk(len(snap_vol) == 1 and mounts.get(snap_vol[0]) == (env.get("WIKI_SNAPSHOT_DIR") or {}).get("value"),
    "WIKI_SNAPSHOT_DIR is where the wiki-snapshots volume is mounted")
work = (env.get("WIKI_SNAPSHOT_WORK_DIR") or {}).get("value")
work_vol = [n for n, p in mounts.items() if p == work and "emptyDir" in vols.get(n, {})]
chk(len(work_vol) == 1, "WIKI_SNAPSHOT_WORK_DIR is an emptyDir mount")
sc = c.get("securityContext") or {}
chk(sc.get("readOnlyRootFilesystem") is True and sc.get("allowPrivilegeEscalation") is False
    and (sc.get("capabilities") or {}).get("drop") == ["ALL"], "CronJob container is locked down")
chk(pod.get("automountServiceAccountToken") is False, "CronJob pod mounts no service-account token")

# The role Job: PostSync, creates exactly the role the CronJob uses, read-only, two tables.
ann = (job.get("metadata") or {}).get("annotations") or {}
chk(ann.get("argocd.argoproj.io/hook") == "PostSync", "role Job is an Argo CD PostSync hook")
jc = job["spec"]["template"]["spec"]["containers"][0]
jenv = env_of(jc)
sql = "\n".join(jc.get("args") or [])
roles = set(re.findall(r"\b(?:CREATE|ALTER) ROLE (\w+)", sql))
chk(roles == {user}, "role Job creates the role the CronJob logs in as (%s)" % sorted(roles))
grants = re.findall(r"GRANT\s+(.+?)\s+ON\s+TABLE\s+(.+?)\s+TO\s+(\w+)", sql)
content = [g for g in grants if g[1] != "public.wiki_snapshot_state"]
chk(content == [("SELECT", "public.wiki_page, public.wiki_attachment", user)],
    "on the wiki's content the role gets SELECT on wiki_page and wiki_attachment only (got %r)" % content)
# hugmesh-generator#1607: the job writes its own results into wiki_snapshot_state, and
# nothing else anywhere. Column grants only; never the schedule or retention an admin sets.
state = [g for g in grants if g[1] == "public.wiki_snapshot_state"]
chk(all(g[2] == user for g in state), "wiki_snapshot_state grants go to the snapshot role")
verbs = {re.match(r"(\w+)", g[0]).group(1): g[0] for g in state}
chk(sorted(verbs) == ["INSERT", "SELECT", "UPDATE"] and len(state) == 3,
    "on wiki_snapshot_state the role gets SELECT, and INSERT and UPDATE by column (got %r)" % sorted(verbs))
def cols(v):
    m = re.match(r"\w+\s*\(([^)]*)\)", verbs.get(v, ""))
    return {c.strip() for c in m.group(1).split(",")} if m else None
admin_cols = {"nightly", "nightly_hour_utc", "after_publishes", "keep_snapshots"}
for v in ("INSERT", "UPDATE"):
    c = cols(v)
    chk(c is not None and not (c & admin_cols),
        "the role's %s on wiki_snapshot_state is by column and leaves out the schedule (%r)" % (v, sorted(c or [])))
chk(cols("UPDATE") is not None and {"rebuild_requested_at", "rollback_requested_file"} <= cols("UPDATE"),
    "the role may clear the Rebuild now and roll-back requests it acted on")
chk(re.search(r"to_regclass\('public\.wiki_snapshot_state'\) IS NULL THEN.*?RETURN;", sql, re.S) is not None,
    "the wiki_snapshot_state grants wait for the table (an older wiki-bff has none)")
writes = re.findall(r"GRANT\s+(?:ALL|INSERT|UPDATE|DELETE|TRUNCATE)\b[^;]*?ON\s+TABLE\s+(\S+)", sql, re.I)
chk(writes and set(writes) == {"public.wiki_snapshot_state"},
    "the role's only write grants are on wiki_snapshot_state (got %r)" % writes)
chk(not re.search(r"GRANT\s+(?:ALL|DELETE|TRUNCATE)", sql, re.I), "the role can never delete or truncate")
chk("default_transaction_read_only = on" in sql, "the role's transactions are read-only by default")
chk(not re.search(r"(?<!NO)(?:SUPERUSER|CREATEROLE|CREATEDB|BYPASSRLS)\b", sql), "the role gets no superuser, createrole, createdb or bypassrls")
jsec = secret_of(jenv.get("WIKIBFF_SNAPSHOT_PASSWORD"))
chk(jsec == sec, "role Job sets the password the CronJob logs in with")
chk(secret_of(jenv.get("PGPASSWORD")).get("name") == "wiki-bff-db-auth" and (jenv.get("PGUSER") or {}).get("value") == "wikibff",
    "role Job connects as the owner role wikibff")
chk("to_regclass('public.wiki_page')" in sql and "RAISE EXCEPTION" in sql,
    "role Job fails (and retries) while wiki-bff's tables do not exist yet")

# The password: an ExternalSecret over the property gen-cluster-secrets.sh seeds.
es = one(docs("external-secrets", "secretstore.yaml"), "ExternalSecret", "wiki-bff-db-snapshot-auth")
ok_es = False
if es:
    tgt = ((es.get("spec") or {}).get("target") or {}).get("name")
    data = (es.get("spec") or {}).get("data") or []
    ok_es = ((es.get("metadata") or {}).get("namespace") == "hugmesh-backend" and tgt == "wiki-bff-db-snapshot-auth"
             and data == [{"secretKey": "password",
                           "remoteRef": {"key": "hugmesh/wiki-bff-db", "property": "snapshot_password"}}])
chk(ok_es, "ExternalSecret wiki-bff-db-snapshot-auth reads hugmesh/wiki-bff-db snapshot_password into hugmesh-backend")
gen = open(os.path.join(repo, "scripts", "gen-cluster-secrets.sh"), encoding="utf-8").read()
put = re.search(r'vault kv put "\$\{VAULT_KV_MOUNT\}/\$\{BASE\}/wiki-bff-db" \\\n((?:\s+\w+="[^"]*"(?: \\)?\n)+)', gen)
chk(bool(put) and 'snapshot_password="${WIKI_BFF_DB_SNAPSHOT_PASSWORD}"' in put.group(1),
    "gen-cluster-secrets.sh seeds snapshot_password on wiki-bff-db in Vault")
chk(re.search(r'^WIKI_BFF_DB_SNAPSHOT_PASSWORD="\$\(openssl rand', gen, re.M) is not None,
    "gen-cluster-secrets.sh generates WIKI_BFF_DB_SNAPSHOT_PASSWORD")
chk(re.search(r'"wiki-bff-db-snapshot-auth": \{\s*"password": os.environ\["WIKI_BFF_DB_SNAPSHOT_PASSWORD"\]', gen) is not None,
    "gen-cluster-secrets.sh's offline bundle carries wiki-bff-db-snapshot-auth")

# The network: wiki-bff-db admits both pods by their template labels.
np = one(docs("networkpolicy", "db-ingress.yaml"), "NetworkPolicy", "db-ingress-wiki-bff-db")
admitted = set()
for rule in ((np or {}).get("spec") or {}).get("ingress") or []:
    for peer in rule.get("from") or []:
        lab = ((peer.get("podSelector") or {}).get("matchLabels") or {}).get("app")
        if lab and "namespaceSelector" not in peer:
            admitted.add(lab)
for what, labels in (("CronJob", spec["jobTemplate"]["spec"]["template"]["metadata"]["labels"]),
                     ("role Job", job["spec"]["template"]["metadata"]["labels"])):
    chk(labels.get("app") in admitted, "db-ingress-wiki-bff-db admits the %s's pods (app=%s)" % (what, labels.get("app")))

for r in res: print("%s %s" % r)
PY
)"
rc=$?
[ "${rc}" -eq 0 ] || { echo "  FAIL the checker itself exited ${rc}"; echo "${OUT}"; exit 1; }

P=0; F=0
while IFS= read -r line; do
  case "${line}" in
    PASS\ *) echo "  ${line}"; P=$((P+1)) ;;
    FAIL\ *) echo "  ${line}"; F=$((F+1)) ;;
    *) [ -n "${line}" ] && echo "  ${line}" ;;
  esac
done <<<"${OUT}"

[ "${P}" -gt 0 ] || { echo "  FAIL no check ran"; F=$((F+1)); }
echo "== ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

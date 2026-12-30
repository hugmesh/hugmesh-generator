#!/usr/bin/env bash
# =============================================================================
# test-tuwunel-instance-block-sync.sh — the Matrix instance-block apply CronJob
# (hugmesh-generator#564; operator choice 2026-12-23, 2A: the job edits the live
# setting, the cluster sync leaves that one setting alone, and the job restarts the
# Matrix server).
#
# Offline: python3 (PyYAML, tomllib) and bash; kubectl is optional (its leg SKIPs
# loudly without it). The script under test is EXTRACTED from the manifest and RUN,
# so a test cannot pass against a copy that is not the shipped one.
#
# WHAT THIS PINS
#   1. plan over the REAL tuwunel-config: one anchored pattern per blocked server,
#      sorted and de-duplicated, a dot as [.] (no backslash anywhere), and the value
#      reads the same as JSON and as a TOML array.
#   2. The patterns match the blocked host and not a look-alike, a sub-domain or a
#      longer name.
#   3. tuwunel.toml's own entries are kept first, in order (an env value replaces the
#      file's key); an empty answer with none of them is "[]".
#   4. Refusals (exit 2): a malformed name, an IP, a port, a regex smuggled in as a
#      name, this server's own name (from the toml or the server-name override), an
#      answer that is not a list.
#   5. apply, with the network and the Kubernetes API stubbed: inert (exit 0, nothing
#      called) without the Casdoor login or the client cert; a new list writes the
#      ConfigMap and sets the Deployment hash; the same list again changes nothing; a
#      written ConfigMap with a stale Deployment hash restarts only; a federation-api
#      failure (exit 1) and a refusal (exit 2) write nothing.
#      The admins' own block rules (admin-bff, #1644) join the list; one that cannot be
#      blocked is left out and reported, never a stop; admin-bff failing changes nothing,
#      a 404 means no rules; rules are reported live only once the restart is complete.
#   6. The manifests: the CronJob is in the tuwunel kustomization, hardened (non-root,
#      read-only root, no capabilities, its own ServiceAccount, both Secrets optional);
#      the Role grants get/patch on exactly the one ConfigMap and the one Deployment;
#      the ConfigMap ships with no `forbidden` key; the Deployment reads the env from it
#      optionally; apps/30-tuwunel ignores exactly those two fields, by name, and syncs
#      with RespectIgnoreDifferences.
#   7. The wiring: the Casdoor app (casdoor-init APPS, init_data user, ROLE_SERVICE
#      member), its Vault key (CASDOOR_APPS) and ExternalSecret, the client cert's
#      Vault PKI role and ExternalSecret (named in the base-rewrite reject list).
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
MAN="${REPO}/specs/cluster/manifests/tuwunel"
JOB="${MAN}/instance-block-sync-job.yaml"

P=0; F=0; S=0
ok(){ echo "  PASS $*"; P=$((P+1)); }
bad(){ echo "  FAIL $*"; F=$((F+1)); }
skip(){ echo "  SKIP $*"; S=$((S+1)); }

command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 not available"; exit 2; }
python3 -I -c 'import yaml, tomllib' 2>/dev/null || { echo "  FAIL python3 needs PyYAML and tomllib (3.11+)"; exit 2; }

W="$(mktemp -d "${TMPDIR:-/tmp}/test-tuwunel-instance-block-sync.XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT

echo "== tuwunel instance-block apply CronJob (#564) =="

# --- extract the shipped script and the shipped config -----------------------
python3 -I - "$JOB" "${MAN}/tuwunel.yaml" "$W" <<'PY' || { echo "  FAIL cannot extract the script/config"; exit 2; }
import sys, yaml
job, tuw, w = sys.argv[1:]
for d in yaml.safe_load_all(open(job)):
    if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "tuwunel-instance-block-sync-script":
        open(w + "/sync.py", "w").write(d["data"]["sync.py"])
for d in yaml.safe_load_all(open(tuw)):
    if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "tuwunel-config":
        open(w + "/real.toml", "w").write(d["data"]["tuwunel.toml"])
PY
[ -s "$W/sync.py" ] && [ -s "$W/real.toml" ] || { echo "  FAIL extraction produced an empty file"; exit 2; }

SYNC="$W/sync.py"
plan(){ python3 -I "$SYNC" plan "$@"; }

printf '[{"server":"spam.example","requestId":3},{"server":"Evil.Example.","requestId":1},{"server":"evil.example","requestId":2}]' > "$W/answer.json"

# --- 1 / 2. the real config ---------------------------------------------------
plan "$W/real.toml" "$W/answer.json" > "$W/value" 2> "$W/err"; rc=$?
[ "$rc" = 0 ] && ok "1 plan over the real config: exit 0" || bad "1 plan: exit $rc: $(head -c 300 "$W/err")"
python3 -I - "$W/value" <<'PY' && ok "1 one anchored pattern per server, sorted, [.] for a dot, no backslash; JSON and TOML read it alike" || bad "1 the value is wrong: $(cat "$W/value")"
import json, sys, tomllib
v = open(sys.argv[1]).read().strip()
assert "\\" not in v, v
j = json.loads(v)
assert j == ["^evil[.]example$", "^spam[.]example$"], j
assert tomllib.loads("k = " + v)["k"] == j
PY
python3 -I - "$W/value" <<'PY' && ok "2 the patterns match the blocked host and not a look-alike, sub-domain or longer name" || bad "2 the patterns match the wrong hosts"
import json, re, sys
ps = json.loads(open(sys.argv[1]).read())
rs = [re.compile(p) for p in ps]
hit = lambda h: any(r.search(h) for r in rs)
assert hit("evil.example") and hit("spam.example")
for miss in ("evilXexample", "a.evil.example", "evil.example.com", "notevil.example", "evil-example"):
    assert not hit(miss), miss
PY

# --- 3. the file's own entries --------------------------------------------------
python3 -I - "$W/real.toml" "$W/ops.toml" <<'PY'
import sys
s = open(sys.argv[1]).read()
s = s.replace('server_name = "hugmesh.net"', 'server_name = "hugmesh.net"\nforbidden_remote_server_names = ["^zz[.]operator$", "^aa[.]operator$"]', 1)
open(sys.argv[2], "w").write(s)
PY
plan "$W/ops.toml" "$W/answer.json" > "$W/ops.value" 2>&1; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$W/ops.value")" = '["^zz[.]operator$","^aa[.]operator$","^evil[.]example$","^spam[.]example$"]' ] \
  && ok "3 tuwunel.toml's own entries come first, in their order" || bad "3 file entries (rc=$rc): $(cat "$W/ops.value")"
echo '[]' > "$W/empty.json"
[ "$(plan "$W/real.toml" "$W/empty.json")" = "[]" ] && ok "3 nothing blocked and no file entries: []" || bad "3 an empty answer is not []"

# --- 4. refusals --------------------------------------------------------------
refuse(){  # refuse LABEL ANSWER_JSON [SERVER_NAME]
  printf '%s' "$2" > "$W/ref.json"
  plan "$W/real.toml" "$W/ref.json" ${3:+"$3"} > "$W/ref.out" 2>&1; local rc=$?
  if [ "$rc" = 2 ] && grep -F "REFUSED" "$W/ref.out" >/dev/null; then ok "4 refuses $1"
  else bad "4 $1: rc=$rc $(head -c 120 "$W/ref.out")"; fi
}
refuse "a malformed name" '[{"server":"evil..example"}]'
refuse "an IP" '[{"server":"10.0.0.1"}]'
refuse "a port" '[{"server":"evil.example:8448"}]'
refuse "a regex as a name" '[{"server":".*"}]'
refuse "this server's own name (toml)" '[{"server":"HugMesh.net."}]'
refuse "this server's own name (override)" '[{"server":"matrix.acme.example"}]' matrix.acme.example
refuse "an answer that is not a list" '{"server":"evil.example"}'
refuse "a row without a server" '[{"target":"evil.example"}]'

# --- 5. apply, stubbed --------------------------------------------------------
python3 -I - "$SYNC" "$W/real.toml" <<'PY' && ok "5 apply: inert without secrets; writes then restarts; no change twice; restart-only retry; failures write nothing" || bad "5 apply (see above)"
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("sync", sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
toml = open(sys.argv[2]).read()

def harness(files, answer, cm_data, dep_hash, fail=None, rules=(), ready=1):
    state = {"cm": dict(cm_data), "hash": dep_hash, "patches": [], "fed": 0, "reports": []}
    def _read(p):
        if p == "/etc/tuwunel/tuwunel.toml": return toml
        return files.get(p, "")
    def exists(p): return p in files
    def service_token(*a): return "tok"
    def _call(method, url, **kw):
        state["fed"] += 1
        assert kw["headers"]["Authorization"] == "Bearer tok", kw
        if "federation-policy" in url:
            if fail == "admin": raise OSError("connection refused")
            if fail in (403, 404): raise m.urllib.error.HTTPError(url, fail, "x", {}, None)
            if method == "POST":
                assert url.endswith("/matrix/report"), url
                state["reports"].append(json.loads(kw["body"]))
                if fail == "report": raise OSError("connection reset")
                return None
            return list(rules)
        if fail == "federation": raise OSError("connection refused")
        return answer
    def kube(method, path, body=None):
        if method == "GET" and "/configmaps/" in path: return {"data": dict(state["cm"])}
        if method == "GET": return {"metadata": {"generation": 2}, "status": {"observedGeneration": 2, "updatedReplicas": 1, "availableReplicas": ready}, "spec": {"template": {"metadata": {"annotations": {m.HASH_ANNOTATION: state["hash"]} if state["hash"] else {}}}}}
        state["patches"].append((path.rsplit("/", 2)[-2], body))
        if "/configmaps/" in path: state["cm"].update(body["data"])
        else: state["hash"] = body["spec"]["template"]["metadata"]["annotations"][m.HASH_ANNOTATION]
    m._read, m.service_token, m._call, m.kube = _read, service_token, _call, kube
    m.os.path.exists = exists
    class Ctx:
        def load_cert_chain(self, *a): pass
    m.ssl.create_default_context = lambda **kw: Ctx()
    rc = m.apply()
    return rc, state

secrets = {"/casdoor/clientId": "app-instance-block", "/casdoor/clientSecret": "s",
           "/mtls/tls.crt": "c", "/mtls/tls.key": "k", "/mtls/ca.crt": "a"}
ans = [{"server": "evil.example"}]
want = '["^evil[.]example$"]'

for missing in ("/casdoor/clientSecret", "/mtls/tls.key"):
    f = {k: v for k, v in secrets.items() if k != missing}
    rc, st = harness(f, ans, {}, None)
    assert rc == 0 and st["fed"] == 0 and not st["patches"], (missing, rc, st)

rc, st = harness(secrets, ans, {}, None)
assert rc == 0 and [p[0] for p in st["patches"]] == ["configmaps", "deployments"], st
assert st["cm"]["forbidden"] == want and st["hash"] == m.value_hash(want), st

rc, st2 = harness(secrets, ans, {"forbidden": want}, m.value_hash(want))
assert rc == 0 and not st2["patches"], st2

rc, st3 = harness(secrets, ans, {"forbidden": want}, "stale")
assert rc == 0 and [p[0] for p in st3["patches"]] == ["deployments"], st3

rc, st4 = harness(secrets, ans, {}, None, fail="federation")
assert rc == 1 and not st4["patches"], st4

rc, st5 = harness(secrets, [{"server": "hugmesh.net"}], {}, None)
assert rc == 2 and not st5["patches"], st5

rc, st6 = harness(secrets, [], {"forbidden": want}, m.value_hash(want))   # an approved un-block
assert rc == 0 and st6["cm"]["forbidden"] == "[]" and st6["hash"] == m.value_hash("[]"), st6

# the admins' rules (#1644): merged with the approved blocks, a bad one left out and reported
rules = [{"server": "bad.example"}, {"server": "evil.example"}, {"server": "10.0.0.1"}, {"server": "hugmesh.net"}]
both = '["^bad[.]example$","^evil[.]example$"]'
rc, st7 = harness(secrets, ans, {}, None, rules=rules)
assert rc == 0 and st7["cm"]["forbidden"] == both and not st7["reports"], st7      # restarting: not live yet
for ready, n in ((0, 0), (1, 1)):
    rc, st8 = harness(secrets, ans, {"forbidden": both}, m.value_hash(both), rules=rules, ready=ready)
    assert rc == 0 and not st8["patches"] and len(st8["reports"]) == n, (ready, st8)
assert st8["reports"][0]["applied"] == ["bad.example", "evil.example"], st8
assert [r["server"] for r in st8["reports"][0]["refused"]] == ["10.0.0.1", "hugmesh.net"], st8
rc, st9 = harness(secrets, ans, {"forbidden": both}, m.value_hash(both), rules=rules, fail="report")
assert rc == 0 and not st9["patches"], st9
for fail in ("admin", 403):                                   # never a silent un-block
    rc, st10 = harness(secrets, ans, {"forbidden": both}, m.value_hash(both), rules=rules, fail=fail)
    assert rc == 1 and not st10["patches"], (fail, st10)
rc, st11 = harness(secrets, ans, {}, None, fail=404)          # an older admin-bff
assert rc == 0 and st11["cm"]["forbidden"] == want, st11
rc, st12 = harness(secrets, ans, {}, None, rules=[{"host": "x"}])
assert rc == 2 and not st12["patches"], st12
PY

# --- 6. the manifests ---------------------------------------------------------
grep -v '^\s*#' "${MAN}/kustomization.yaml" | grep -F "instance-block-sync-job.yaml" >/dev/null \
  && ok "6 the tuwunel kustomization lists the CronJob" || bad "6 the tuwunel kustomization does not list the CronJob"
python3 -I - "$JOB" "${MAN}/tuwunel.yaml" "${REPO}/specs/cluster/apps/30-tuwunel.yaml" <<'PY' && ok "6 CronJob hardened, Role exact, ConfigMap empty, env optional, Argo ignores exactly the two fields" || bad "6 the manifests (see above)"
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
kind = lambda k, n: next(d for d in docs if d["kind"] == k and d["metadata"]["name"] == n)
cj = kind("CronJob", "tuwunel-instance-block-sync")
assert cj["spec"]["concurrencyPolicy"] == "Forbid", cj["spec"]
pod = cj["spec"]["jobTemplate"]["spec"]["template"]["spec"]
assert pod["serviceAccountName"] == "tuwunel-instance-block-sync"
assert pod["securityContext"]["runAsNonRoot"] is True
for c in pod["containers"]:
    sc = c["securityContext"]
    assert sc["readOnlyRootFilesystem"] is True and sc["allowPrivilegeEscalation"] is False
    assert sc["capabilities"]["drop"] == ["ALL"]
    assert all(v.get("readOnly") is True for v in c["volumeMounts"]), c["volumeMounts"]
    assert c["command"][-1] == "apply"
secrets = {v["secret"]["secretName"]: v["secret"] for v in pod["volumes"] if "secret" in v}
assert set(secrets) == {"tuwunel-instance-block-casdoor", "tuwunel-instance-block-mtls"}, secrets
assert all(s.get("optional") is True for s in secrets.values()), secrets
role = kind("Role", "tuwunel-instance-block-sync")
got = sorted((r["apiGroups"][0], r["resources"][0], tuple(r["resourceNames"]), tuple(sorted(r["verbs"]))) for r in role["rules"])
assert got == [("", "configmaps", ("tuwunel-instance-blocks",), ("get", "patch")),
               ("apps", "deployments", ("tuwunel",), ("get", "patch"))], got
rb = kind("RoleBinding", "tuwunel-instance-block-sync")
assert rb["subjects"] == [{"kind": "ServiceAccount", "name": "tuwunel-instance-block-sync", "namespace": "hugmesh-backend"}]
cm = kind("ConfigMap", "tuwunel-instance-blocks")
assert "forbidden" not in (cm.get("data") or {}), cm
tuw = [d for d in yaml.safe_load_all(open(sys.argv[2])) if d and d["kind"] == "Deployment" and d["metadata"]["name"] == "tuwunel"][0]
env = [e for c in tuw["spec"]["template"]["spec"]["containers"] for e in c.get("env", []) if e["name"] == "TUWUNEL_FORBIDDEN_REMOTE_SERVER_NAMES"]
assert env == [{"name": "TUWUNEL_FORBIDDEN_REMOTE_SERVER_NAMES",
                "valueFrom": {"configMapKeyRef": {"name": "tuwunel-instance-blocks", "key": "forbidden", "optional": True}}}], env
app = yaml.safe_load(open(sys.argv[3]))
assert "RespectIgnoreDifferences=true" in app["spec"]["syncPolicy"]["syncOptions"]
ign = sorted((i.get("group", ""), i["kind"], i["name"], tuple(i["jsonPointers"])) for i in app["spec"]["ignoreDifferences"])
assert ign == [("", "ConfigMap", "tuwunel-instance-blocks", ("/data",)),
               ("apps", "Deployment", "tuwunel", ("/spec/template/metadata/annotations/hugmesh.net~1instance-blocks-hash",))], ign
src = open(sys.argv[1]).read()
assert 'HASH_ANNOTATION = "hugmesh.net/instance-blocks-hash"' in src
PY

# --- 7. the wiring ------------------------------------------------------------
python3 -I - "$REPO" <<'PY' && ok "7 Casdoor app, ROLE_SERVICE member, Vault key, both ExternalSecrets and the PKI role are wired" || bad "7 the wiring (see above)"
import json, re, sys, yaml
r = sys.argv[1]
init = open(r + "/specs/cluster/manifests/casdoor/init-job.yaml").read()
assert re.search(r'^\s*"instance-block": "ROLE_SERVICE",', init, re.M), "casdoor-init APPS"
data = [d for d in yaml.safe_load_all(open(r + "/specs/cluster/manifests/casdoor/init-data-configmap.yaml")) if d]
blob = json.loads(next(v for d in data for v in (d.get("data") or {}).values() if '"roles"' in v))
svc = next(x for x in blob["roles"] if x["name"] == "ROLE_SERVICE")
assert "hugmesh/svc-instance-block" in svc["users"], svc
assert any(u["name"] == "svc-instance-block" for u in blob["users"])
gen = open(r + "/scripts/gen-cluster-secrets.sh").read()
apps = re.search(r'^CASDOOR_APPS="([^"]+)"', gen, re.M).group(1).split()
assert "instance-block" in apps, apps
eso = [d for d in yaml.safe_load_all(open(r + "/specs/cluster/manifests/external-secrets/tuwunel-externalsecrets.yaml")) if d]
cas = next(d for d in eso if d["kind"] == "ExternalSecret" and d["metadata"]["name"] == "tuwunel-instance-block-casdoor")
assert cas["metadata"]["namespace"] == "hugmesh-backend"
assert cas["spec"]["target"]["template"]["data"]["clientId"] == "app-instance-block"
assert cas["spec"]["data"][0]["remoteRef"] == {"key": "hugmesh/casdoor-apps", "property": "instance-block"}
gen_ = next(d for d in eso if d["kind"] == "VaultDynamicSecret" and d["metadata"]["name"] == "tuwunel-instance-block-mtls")
assert gen_["spec"]["path"] == "pki_int/issue/tuwunel-instance-block"
assert any(d["kind"] == "ExternalSecret" and d["metadata"]["name"] == "tuwunel-instance-block-mtls" for d in eso)
pki = open(r + "/specs/cluster/manifests/vault-pki/pki-init-configmap.yaml").read()
assert "tuwunel-instance-block:tuwunel-instance-block.hugmesh-backend" in pki
k = yaml.safe_load(open(r + "/specs/cluster/manifests/external-secrets/kustomization.yaml"))
rej = [x["name"] for t in k["replacements"][0]["targets"] for x in t.get("reject", [])]
assert "tuwunel-instance-block-mtls" in rej, "the dataFrom-only ExternalSecret must be named out of the base rewrite"
PY

if command -v kubectl >/dev/null 2>&1; then
  n="$(kubectl kustomize "$MAN" 2>"$W/k.err" | grep -c 'name: tuwunel-instance-block')"
  [ "$n" -ge 5 ] && ok "6 the shipped tuwunel kustomization renders the CronJob and its objects" || bad "6 kustomize rendered $n: $(head -c 200 "$W/k.err")"
else
  skip "6 kustomize leg (no kubectl in this image)"
fi

echo "== $P passed, $F failed, $S skipped =="
[ "$F" -eq 0 ] || exit 1
exit 0

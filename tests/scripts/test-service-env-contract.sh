#!/usr/bin/env bash
# test-service-env-contract.sh — the gate for "the cluster manifests do not tell the
# services what they need, so the services fall back to defaults that name things this
# cluster does not have".
#
# WHY THIS EXISTS. The GitOps cluster payload was stood up for the first time on
# 2026-08-05 (KIND_PROFILE=sso). The native-login chain hit FIVE configuration blockers
# back to back, each only visible after fixing the one before it
# (docs/KIND-SSO-E2E-FINDINGS.md #11-#15): CASDOOR_ORG unset ("The user:
# <pre-rebrand-org>/e2e-user doesn't exist"), the OIDC client-id defaulting to `user-bff`
# against a registered `app-user-bff` ("Invalid client_id"), a pre-rebrand redirect-uri,
# NXDOMAIN namespace defaults, and admin-bff unable to START on an unresolved
# ${SVC_PASSWORD}. Every one had an override in tests/stack/compose.local.yaml, several
# with a comment naming the exact error, that had never reached specs/cluster.
#
# WHY IT LOOKS LIKE THIS. The first version of this gate asserted a hand-written list of
# keys. It was green on a tree that still carried 23 more instances of the same defect
# and two Deployments emitting `casdoor.hugmesh-casdoor.svc.cluster.local` — a namespace
# that has never existed. A list catches what someone typed into it; the defect IS the
# thing nobody typed. So the completeness half is now DERIVED
# (tests/scripts/service_env_defaults.py): each service's OWN application.yml supplies
# the keys and their fallbacks, this specs/cluster tree supplies which namespaces and
# domains exist, and any placeholder whose default names something absent must be
# overridden. Only the IdP/Vault agreement rules — the things no config file could tell
# you — remain written down, in specs/cluster/service-env-contract.yaml.
#
# THE SERVICE CHECKOUTS ARE PART OF THE GATE, NOT A CONVENIENCE. Without them the
# derived check has nothing to derive from, so the checker exits 3 INCOMPLETE and this
# script fails. Same lesson as lint:reserved-prefixes, which spent months green while
# its most valuable stage printed "[SKIP] … (not checked out)".
#
# Negative controls below cover: the four verbatim blockers; the OTHER side drifting
# (casdoor-init moving while the manifests stay correct); the bootstrap disagreeing with
# itself; an unreadable casdoor-init (must ABORT, not pass); a BRAND-NEW stale default
# invented in a service repo, under a key and a namespace that appear nowhere in this
# repo; the CLUSTER side moving (a namespace deleted out from under a correct manifest);
# a whole new BFF arriving; and the sources going missing, which must be INCOMPLETE and
# never green.
#
# Offline: no cluster, no kubectl, no network; writes only into its own mktemp dir.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECKER="${REPO}/tests/scripts/service_env_contract.py"

command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 not available"; exit 1; }
python3 -c 'import yaml' 2>/dev/null || { echo "  FAIL PyYAML not available (pip install pyyaml)"; exit 1; }
[ -f "${CHECKER}" ] || { echo "  FAIL missing checker: ${CHECKER}"; exit 1; }

echo "== service env-contract gate =="
echo "-- positive: the repo's own specs/cluster must satisfy the contract --"
python3 "${CHECKER}" "${REPO}/specs/cluster"
RC=$?
if [ "${RC}" -eq 3 ]; then
  echo
  echo "== service env contract: INCOMPLETE =="
  echo "   The derived check needs the first-party BFF checkouts. Set SERVICE_SRC_ROOT"
  echo "   (CI clones them; locally, sibling checkouts next to this repo are found"
  echo "   automatically). A green run without them would be a lie, so this is a FAIL."
  exit 1
fi
if [ "${RC}" -ne 0 ]; then
  echo
  echo "== service env contract: FAIL (see above) =="
  exit 1
fi

# The source root the positive run resolved — the negative controls stage a COPY of it
# so a control can plant a defect in a service repo without touching the checkout.
SRC_ROOT="$(python3 "${CHECKER}" "${REPO}/specs/cluster" 2>/dev/null | sed -n 's/^  --   service sources: \(.*\) (.*$/\1/p' | head -1)"
[ -d "${SRC_ROOT}" ] || { echo "  FAIL could not determine the service-source root"; exit 1; }

# ── NEGATIVE CONTROLS ────────────────────────────────────────────────────────
echo
echo "-- negative controls: each injected defect must be caught --"
NEG_P=0; NEG_F=0
neg_ok(){   echo "  PASS negative control: $*"; NEG_P=$((NEG_P+1)); }
neg_bad(){  echo "  FAIL negative control: $*"; NEG_F=$((NEG_F+1)); }

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
# One pristine copy of the service sources; controls that need to mutate them copy again.
#
# ONLY the files the checker actually reads — every `hugmesh-*/src/main/resources/
# application.yml` under the resolved root — not the root itself. `cp -r "${SRC_ROOT}"`
# is fine when SERVICE_SRC_ROOT points at CI's dedicated clone dir, but the LOCAL
# fallback root is the operator's whole sibling-checkout tree (dozens of repos,
# node_modules, build output, many GB): copying it once per control is not viable, and
# when it fails every control reports "injection itself failed" — 19 red controls that
# say nothing about the gate. resolve_service_src() only requires that each needed repo
# has its application.yml, so this minimal tree satisfies it exactly.
stage_pristine_sources() {
  local dest="$1" src ymls=0
  mkdir -p "${dest}"
  for src in "${SRC_ROOT}"/hugmesh-*/src/main/resources/application.yml; do
    [ -f "${src}" ] || continue
    local repo; repo="${src#"${SRC_ROOT}"/}"; repo="${repo%%/*}"
    mkdir -p "${dest}/${repo}/src/main/resources"
    cp "${src}" "${dest}/${repo}/src/main/resources/application.yml"
    # The Java half of the packaged defaults (finding 26): the checker reads src/main/java too
    # and refuses (INCOMPLETE) a service tree that lacks it, so the staged copy carries it.
    if [ -d "${SRC_ROOT}/${repo}/src/main/java" ]; then
      mkdir -p "${dest}/${repo}/src/main"
      cp -r "${SRC_ROOT}/${repo}/src/main/java" "${dest}/${repo}/src/main/java"
    fi
    ymls=$((ymls+1))
  done
  # ANTI-VACUITY: an empty stage makes every control below fail as "injection failed"
  # (or, worse, pass for the wrong reason) while looking like a gate problem.
  [ "${ymls}" -gt 0 ] || { echo "  FAIL staged ZERO service application.yml files from ${SRC_ROOT}"; exit 1; }
}
stage_pristine_sources "${WORK}/src-pristine"

# $1 = label, $2 = expected "[check-id] … substring" in the failure output,
# $3 = shell snippet run with $T = staged specs/cluster and $S = staged service sources.
expect_catch() {
  local label="$1" want="$2" inject="$3"
  local T="${WORK}/tree" S="${WORK}/src"
  rm -rf "${T}" "${S}"
  cp -r "${REPO}/specs/cluster" "${T}"
  cp -r "${WORK}/src-pristine" "${S}"
  ( T="${T}"; S="${S}"; eval "${inject}" ) || { neg_bad "${label} (injection itself failed)"; return; }
  local out rc
  out="$(SERVICE_SRC_ROOT="${S}" python3 "${CHECKER}" "${T}" 2>&1)"; rc=$?
  if [ "${rc}" -ne 0 ] && grep -qF "${want}" <<<"${out}"; then
    neg_ok "${label} -> caught (${want})"
  else
    neg_bad "${label} NOT caught (rc=${rc}); wanted ${want}. Output:"
    sed 's/^/        /' <<<"${out}" | tail -25
  fi
}

# Same, but the defect is injected by a shell FUNCTION taking $1=staged specs/cluster
# and $2=staged service sources. Used wherever the injected text is itself full of
# `${...}` — a Spring placeholder inside an eval'd string is unreadable and, worse,
# silently degrades into a control that injects nothing and "passes".
expect_catch_fn() {
  local label="$1" want="$2" fn="$3"
  local T="${WORK}/tree" S="${WORK}/src"
  rm -rf "${T}" "${S}"
  cp -r "${REPO}/specs/cluster" "${T}"
  cp -r "${WORK}/src-pristine" "${S}"
  "${fn}" "${T}" "${S}" || { neg_bad "${label} (injection itself failed)"; return; }
  local out rc
  out="$(SERVICE_SRC_ROOT="${S}" python3 "${CHECKER}" "${T}" 2>&1)"; rc=$?
  if [ "${rc}" -ne 0 ] && grep -qF "${want}" <<<"${out}"; then
    neg_ok "${label} -> caught (${want})"
  else
    neg_bad "${label} NOT caught (rc=${rc}); wanted ${want}. Output:"
    sed 's/^/        /' <<<"${out}" | tail -25
  fi
}

# The inverse of expect_catch_fn: the injected change must leave the gate GREEN (rc 0, no
# failure line). Without it a rule that over-fires on every Java string would still pass
# every "must be caught" control above; this is what keeps the Java rules narrow.
expect_clean_fn() {
  local label="$1" fn="$2"
  local T="${WORK}/tree" S="${WORK}/src"
  rm -rf "${T}" "${S}"
  cp -r "${REPO}/specs/cluster" "${T}"
  cp -r "${WORK}/src-pristine" "${S}"
  "${fn}" "${T}" "${S}" || { neg_bad "${label} (injection itself failed)"; return; }
  local out rc
  out="$(SERVICE_SRC_ROOT="${S}" python3 "${CHECKER}" "${T}" 2>&1)"; rc=$?
  if [ "${rc}" -eq 0 ] && ! grep -q "^  FAIL" <<<"${out}"; then
    neg_ok "${label} -> stays green"
  else
    neg_bad "${label} went RED (rc=${rc}) when it must stay green. Output:"
    grep -E "^  FAIL|INCOMPLETE" <<<"${out}" | sed 's/^/        /' | head -8
  fi
}

# Helper: rewrite ONE env entry of ONE Deployment in a staged manifest.
# Usage: py_env <tree> <relative manifest> <deployment name> <python snippet over `env`>
PY_ENV='
import sys, yaml
path, dep = sys.argv[1], sys.argv[2]
docs = list(yaml.safe_load_all(open(path, encoding="utf-8")))
for d in docs:
    if d and d.get("kind") == "Deployment" and d["metadata"]["name"] == dep:
        conts = d["spec"]["template"]["spec"]["containers"]
        c = next((x for x in conts if x.get("name") == dep), conts[0])
        env = c["env"]
        exec(sys.argv[3])
yaml.safe_dump_all(docs, open(path, "w", encoding="utf-8"), sort_keys=False)
'

# (1) #11 verbatim: the org override goes missing again.
expect_catch "CASDOOR_ORG dropped from user-bff (finding #11)" \
  "[env-required] hugmesh-user-bff-api: CASDOOR_ORG is NOT set" "
  python3 -c '${PY_ENV}' \"\$T/manifests/user-bff-api/deployment.yaml\" hugmesh-user-bff-api \
    'env[:] = [e for e in env if e[\"name\"] != \"CASDOOR_ORG\"]'
"

# (2) #12 verbatim: the client-id falls back to the app's own default.
expect_catch "OIDC client-id reverted to the app default 'user-bff' (finding #12)" \
  "[casdoor-agreement] hugmesh-user-bff-api: APP_BFF_OIDC_CLIENT_ID" "
  python3 -c '${PY_ENV}' \"\$T/manifests/user-bff-api/deployment.yaml\" hugmesh-user-bff-api \
    '[e.update(value=\"user-bff\") for e in env if e[\"name\"]==\"APP_BFF_OIDC_CLIENT_ID\"]'
"

# (3) #13's defect class: the redirect URI is a host Casdoor never registered.
#     The planted value must be UNREGISTERED — an earlier sweep rebranded this
#     control's literal into `https://hugmesh.net/login/callback`, which is exactly
#     what init-job.yaml DOES register, so the control planted a CORRECT value and
#     could never bite. It went unnoticed because the whole gate was exiting
#     INCOMPLETE. A reserved-for-documentation host cannot be rebranded into a real
#     one by the next sweep.
expect_catch "redirect-uri points at a host Casdoor never registered (finding #13)" \
  "[casdoor-agreement] hugmesh-user-bff-api: APP_BFF_OIDC_REDIRECT_URI" "
  python3 -c '${PY_ENV}' \"\$T/manifests/user-bff-api/deployment.yaml\" hugmesh-user-bff-api \
    '[e.update(value=\"https://login.example.invalid/login/callback\") for e in env if e[\"name\"]==\"APP_BFF_OIDC_REDIRECT_URI\"]'
"

# (4) #15 verbatim: admin-bff loses the mandatory placeholder again. It must be caught
#     TWICE — by the contract (which Secret) and by the DERIVED startup check (the app
#     has no default for it at all), so the second is asserted separately in (5).
expect_catch "SVC_PASSWORD dropped from admin-bff (finding #15)" \
  "[env-required] hugmesh-admin-bff-api: SVC_PASSWORD is NOT set" "
  python3 -c '${PY_ENV}' \"\$T/manifests/admin-bff-api/deployment.yaml\" hugmesh-admin-bff-api \
    'env[:] = [e for e in env if e[\"name\"] != \"SVC_PASSWORD\"]'
"

# (5) …and the same omission seen from the DERIVED side, which needs no contract entry:
#     a placeholder with no packaged default is a pod that never starts.
expect_catch "SVC_PASSWORD dropped — the derived no-default check must bite too" \
  "[env-startup] hugmesh-admin-bff-api: SVC_PASSWORD has NO default" "
  python3 -c '${PY_ENV}' \"\$T/manifests/admin-bff-api/deployment.yaml\" hugmesh-admin-bff-api \
    'env[:] = [e for e in env if e[\"name\"] != \"SVC_PASSWORD\"]'
"

# (6) The subtle version of #15: the ref is there but marked optional, so a missing
#     Secret degrades to an unresolved placeholder + crash-loop instead of a clear
#     CreateContainerConfigError.
expect_catch "SVC_PASSWORD marked optional (hides the missing Secret behind a Spring crash)" \
  "[env-secret] hugmesh-admin-bff-api: SVC_PASSWORD has optional=True" "
  python3 -c '${PY_ENV}' \"\$T/manifests/admin-bff-api/deployment.yaml\" hugmesh-admin-bff-api \
    '[e[\"valueFrom\"][\"secretKeyRef\"].update(optional=True) for e in env if e[\"name\"]==\"SVC_PASSWORD\"]'
"

# (7) A secret reference nothing provisions — the class that cost the whole
#     route-access Secret (findings #3) applied to this env instead.
expect_catch "SVC_PASSWORD points at a Secret key no ExternalSecret materializes" \
  "which NO ExternalSecret materializes" "
  python3 -c '${PY_ENV}' \"\$T/manifests/admin-bff-api/deployment.yaml\" hugmesh-admin-bff-api \
    '[e[\"valueFrom\"][\"secretKeyRef\"].update(key=\"broker-password\") for e in env if e[\"name\"]==\"SVC_PASSWORD\"]' &&
  python3 - \"\$T\" <<'PY'
import sys, pathlib, yaml
p = pathlib.Path(sys.argv[1]) / 'service-env-contract.yaml'
c = yaml.safe_load(p.read_text())
for s in c['services']:
    for r in s.get('requires') or []:
        if r['key'] == 'SVC_PASSWORD':
            r['fromSecret'] = 'user-bff-hs-token/broker-password'
p.write_text(yaml.safe_dump(c, sort_keys=False))
PY
"

# (8) THE OTHER SIDE MOVES. The manifests are untouched and correct; casdoor-init
#     starts registering a different callback. A one-sided check would stay green.
expect_catch "casdoor-init drifts: user-bff redirect override changed (manifests untouched)" \
  "[casdoor-agreement] hugmesh-user-bff-api: APP_BFF_OIDC_REDIRECT_URI" "
  python3 - \"\$T\" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]) / 'manifests/casdoor/init-job.yaml'
s = p.read_text(encoding='utf-8')
old = 'app[\"redirectUris\"] = [\"https://hugmesh.net/login/callback\"]'
assert old in s, 'injection anchor not found'
p.write_text(s.replace(old, 'app[\"redirectUris\"] = [\"https://hugmesh.net/bff/auth/callback\"]'), encoding='utf-8')
PY
"

# (9) THE OTHER SIDE MOVES, org edition: init_data.json seeds one org while the Job
#     env names another. That is exactly how #11 could have been reintroduced from
#     the IdP side rather than the consumer side.
expect_catch "casdoor bootstrap disagrees with itself on the organization" \
  "[casdoor-org] the Casdoor bootstrap does not agree with itself" "
  python3 - \"\$T\" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]) / 'manifests/casdoor/init-data-configmap.yaml'
s = p.read_text(encoding='utf-8')
old = '\"owner\": \"admin\",\n          \"name\": \"hugmesh\",'
assert old in s, 'injection anchor not found'
p.write_text(s.replace(old, '\"owner\": \"admin\",\n          \"name\": \"notthisorg\",', 1), encoding='utf-8')
PY
"

# (10) #12 from the IdP side: the registered clientId prefix changes, so every
#      consumer's pinned `app-user-bff` becomes wrong.
expect_catch "casdoor-init drifts: registered clientId prefix changed" \
  "[casdoor-agreement] hugmesh-admin-bff-api: APP_BFF_OIDC_CLIENT_ID" "
  python3 - \"\$T\" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]) / 'manifests/casdoor/init-job.yaml'
s = p.read_text(encoding='utf-8')
old = 'appname = f\"app-{name}\"'
assert old in s, 'injection anchor not found'
p.write_text(s.replace(old, 'appname = f\"hm-{name}\"'), encoding='utf-8')
PY
"

# (11) #14's shape: a FOREIGN-brand namespace comes back as an EMITTED value. The
#      planted host keeps a non-hugmesh prefix on purpose (a neutral `exampleorg-`
#      stand-in for the retired pre-rebrand spelling) — this control's subject is a
#      foreign identifier resurfacing, so a `hugmesh-` fixture would make it a
#      duplicate of (12) and stop testing what it names.
expect_catch "pre-rebrand namespace reintroduced in an env value (finding #14)" \
  "[stale-ref] hugmesh-user-bff-api/hugmesh-user-bff-api: ADMIN_BFF_INTERNAL_BASE_URL" "
  python3 -c '${PY_ENV}' \"\$T/manifests/user-bff-api/deployment.yaml\" hugmesh-user-bff-api \
    '[e.update(value=\"http://exampleorg-admin-bff-api.exampleorg-backend.svc.cluster.local:8080\") for e in env if e[\"name\"]==\"ADMIN_BFF_INTERNAL_BASE_URL\"]'
"

# (12) …and the version a brand-prefix pattern rule CANNOT see: a perfectly
#      post-rebrand-looking host in a namespace that has simply never existed. Two live
#      Deployments were emitting exactly this shape (casdoor.hugmesh-casdoor…) while the
#      pattern-matching predecessor of this check reported clean.
expect_catch "emitted value names a hugmesh-SHAPED namespace that does not exist" \
  "[stale-ref] hugmesh-user-bff-api/hugmesh-user-bff-api: ADMIN_BFF_INTERNAL_BASE_URL" "
  python3 -c '${PY_ENV}' \"\$T/manifests/user-bff-api/deployment.yaml\" hugmesh-user-bff-api \
    '[e.update(value=\"http://hugmesh-admin-bff-api.hugmesh-services.svc.cluster.local:8080\") for e in env if e[\"name\"]==\"ADMIN_BFF_INTERNAL_BASE_URL\"]'
"

# (12b) The SHORT in-cluster form (`svc.ns.svc`) is the same address, so it gets the
#      same namespace check. The positive run covers the other half: the tube
#      Deployments emit https://kubernetes.default.svc, which must pass.
expect_catch "the short .svc form names a namespace that does not exist" \
  "[stale-ref] hugmesh-user-bff-api/hugmesh-user-bff-api: ADMIN_BFF_INTERNAL_BASE_URL" "
  python3 -c '${PY_ENV}' \"\$T/manifests/user-bff-api/deployment.yaml\" hugmesh-user-bff-api \
    '[e.update(value=\"http://hugmesh-admin-bff-api.hugmesh-services.svc:8080\") for e in env if e[\"name\"]==\"ADMIN_BFF_INTERNAL_BASE_URL\"]'
"

# (12c) ...and a public host that merely contains `.svc.` is still a foreign domain.
expect_catch "a public host with an svc label is not mistaken for an in-cluster address" \
  "sits under 'example.com'" "
  python3 -c '${PY_ENV}' \"\$T/manifests/user-bff-api/deployment.yaml\" hugmesh-user-bff-api \
    '[e.update(value=\"http://kubernetes.default.svc.example.com:8080\") for e in env if e[\"name\"]==\"ADMIN_BFF_INTERNAL_BASE_URL\"]'
"

# (13) THE CONTROL THAT DECIDES WHETHER THIS GATE IS A LIST OR A RULE. A service repo
#      grows a BRAND-NEW placeholder with a stale default — a key name that appears
#      nowhere in this repo, in a namespace with no pre-rebrand string in it, in a
#      service the contract records as holding no IdP rules. Nobody edits any list, and
#      the build must go red.
inject_new_stale_default() {   # $1 = staged specs/cluster, $2 = staged service sources
  cat >> "$2/hugmesh-wiki-bff-api/src/main/resources/application.yml" <<'YAML'

wiki:
  indexer:
    enabled: "${WIKI_INDEXER_ENABLED:false}"
    base-url: "${WIKI_INDEXER_BASE_URL:http://opensearch.hugmesh-search.svc.cluster.local:9200}"
YAML
}
expect_catch_fn "a NEW stale default appears in a service repo (no list mentions it)" \
  "[env-derived] hugmesh-wiki-bff-api: none of WIKI_INDEXER_BASE_URL is set" \
  inject_new_stale_default

# (13b) hugmesh-generator#411: the EMPTY-STRING escape hatch for (13). A
#       Deployment that "overrides" a stale default with the empty string used
#       to satisfy check_derived by NAME alone — `set(hit.names) & set(svc.env)`
#       is true whether the value is a real address or "" — so this reported
#       PASS ("all stale-default keys … are overridden") while the pod actually
#       got an empty base-url, which Spring treats as a malformed URI at call
#       time rather than the stale-but-at-least-named default it replaced. Same
#       injected stale default as (13); the only difference is the manifest DOES
#       set the key, to nothing.
inject_new_stale_default_empty_override() {   # $1 = staged specs/cluster, $2 = staged service sources
  inject_new_stale_default "$1" "$2"
  python3 -c "${PY_ENV}" "$1/manifests/wiki-bff-api/deployment.yaml" hugmesh-wiki-bff-api \
    'env.append({"name": "WIKI_INDEXER_BASE_URL", "value": ""})'
}
expect_catch_fn "a NEW stale default is 'overridden' with an EMPTY string, not a real value" \
  "[env-derived] hugmesh-wiki-bff-api: WIKI_INDEXER_BASE_URL is set to an EMPTY value" \
  inject_new_stale_default_empty_override

# (14) The same rule from the CLUSTER side: the manifests and the services are both
#      unchanged, and the cluster stops providing a namespace. Every address that
#      pointed into it is now dangling — the mirror image of the casdoor-init drift
#      controls above, and the reason "what exists" is read from the tree rather than
#      hard-coded.
inject_namespace_removed() {   # $1 = staged specs/cluster
  python3 - "$1" <<'PY'
import sys, pathlib, yaml
root = pathlib.Path(sys.argv[1])
gone = "hugmesh-inference"
hit = 0
for p in sorted(root.rglob("*.yaml")):
    if p.parent.name == "templates":
        continue
    try:
        docs = [d for d in yaml.safe_load_all(p.read_text(encoding="utf-8")) if d]
    except Exception:
        continue
    changed = False
    keep = []
    for d in docs:
        if isinstance(d, dict) and d.get("kind") == "Namespace" and (d.get("metadata") or {}).get("name") == gone:
            changed = True
            continue
        keep.append(d)
    # also stop DEPLOYING into it, so the namespace is genuinely absent from the tree
    def strip(node):
        global changed
        if isinstance(node, dict):
            for k, v in list(node.items()):
                if k == "namespace" and v == gone:
                    node[k] = "devops"
                    changed = True
                else:
                    strip(v)
        elif isinstance(node, list):
            for v in node:
                strip(v)
    for d in keep:
        strip(d)
    if changed:
        p.write_text(yaml.safe_dump_all(keep, sort_keys=False), encoding="utf-8")
        hit += 1
assert hit, "injection anchor not found: no manifest declares or uses " + gone
PY
}
expect_catch_fn "a namespace is removed from specs/cluster while manifests still address it" \
  "[stale-ref] hugmesh-user-bff-api/hugmesh-user-bff-api: MODERATION_IMAGE_BASE_URL" \
  inject_namespace_removed

# (15) A new first-party BFF lands — WITH its source, so the run gets as far as the
#      classification check — carrying a stale default of its own. Both must bite: the
#      derived check on its packaged default, and coverage on the missing classification.
inject_new_bff() {   # $1 = staged specs/cluster, $2 = staged service sources
  mkdir -p "$1/manifests/newthing-bff-api" "$2/hugmesh-newthing-bff-api/src/main/resources" "$2/hugmesh-newthing-bff-api/src/main/java"
  cat > "$1/manifests/newthing-bff-api/deployment.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: { name: hugmesh-newthing-bff-api, namespace: hugmesh-backend }
spec:
  replicas: 1
  selector: { matchLabels: { app: hugmesh-newthing-bff-api } }
  template:
    metadata: { labels: { app: hugmesh-newthing-bff-api } }
    spec:
      containers:
        - name: hugmesh-newthing-bff-api
          image: hugmesh/newthing-bff-api:dev
          env:
            - { name: CASDOOR_ISSUER_URI, value: "https://id.hugmesh.net" }
YAML
  # Drift-guard fixture: the packaged default deliberately keeps a RETIRED
  # pre-rebrand namespace — that is the exact shape [env-derived] exists to catch
  # when a new BFF arrives carrying its own stale default. Named to be caught.
  cat > "$2/hugmesh-newthing-bff-api/src/main/resources/application.yml" <<'YAML'
newthing:
  peer:
    base-url: "${NEWTHING_PEER_BASE_URL:http://newthing-peer.exampleorg-backend.svc.cluster.local:8080}"
YAML
}
expect_catch_fn "a new BFF arrives carrying its own stale default" \
  "[env-derived] hugmesh-newthing-bff-api: none of NEWTHING_PEER_BASE_URL is set" inject_new_bff
expect_catch_fn "a new first-party *-bff-api Deployment is not classified in the contract" \
  "[coverage] first-party BFF Deployment(s) not classified" inject_new_bff

# (15b) …and the same new BFF with NO source checkout must be INCOMPLETE, not green:
#       an unexaminable service is exactly the state this gate refuses to bless.
inject_new_bff_no_source() { inject_new_bff "$1" "$2"; rm -rf "$2/hugmesh-newthing-bff-api"; }
expect_catch_fn "a new BFF whose source is absent must be INCOMPLETE, not green" \
  "INCOMPLETE [env-derived]" inject_new_bff_no_source

# (15c) hugmesh-generator#410: hugmesh-actions (Deployment hugmesh-api, image
#       hugmesh/actions -- NOT a *-bff-api) must be inside the gate, and the external-
#       integration allowlist must be a NARROW exemption, not a hole. Each control below
#       plants one defect; all must bite.
contract_edit() {   # $1 = staged specs/cluster, $2 = python snippet over `c` (the parsed contract)
  python3 - "$1/service-env-contract.yaml" "$2" <<'PY'
import sys, yaml
path, snippet = sys.argv[1], sys.argv[2]
c = yaml.safe_load(open(path, encoding="utf-8"))
before = yaml.safe_dump(c)
exec(snippet)
assert yaml.safe_dump(c) != before, "injection changed nothing"
yaml.safe_dump(c, open(path, "w", encoding="utf-8"), sort_keys=False)
PY
}
inject_actions_new_stale_default() {   # a NEW dangling-namespace default in hugmesh-actions
  python3 - "$2/hugmesh-actions/src/main/resources/application.yml" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s += "\nplanted:\n  peer:\n    base-url: \"${PLANTED_PEER_URL:http://peer.exampleorg-backend.svc.cluster.local:8080}\"\n"
open(p, "w", encoding="utf-8").write(s)
PY
}
expect_catch_fn "hugmesh-actions (image hugmesh/actions) is inside the derived gate" \
  "[env-derived] hugmesh-api/api: none of PLANTED_PEER_URL is set" inject_actions_new_stale_default
inject_actions_default_moved() {   # the packaged default changes: the exemption must NOT follow it
  sed -i 's#https://api.github.com}#https://api.stale-github.example.com}#' "$2/hugmesh-actions/src/main/resources/application.yml" \
    && grep -q 'stale-github.example.com' "$2/hugmesh-actions/src/main/resources/application.yml"
}
expect_catch_fn "an allowlisted property whose default moves to another foreign host is caught again" \
  "[env-derived] hugmesh-api/api: none of GITHUB_API_BASE_URL is set" inject_actions_default_moved
inject_allowlist_stale() { contract_edit "$1" 'c["externalIntegrations"][0]["property"] = "app.github.no-such-key"'; }
expect_catch_fn "a stale externalIntegrations entry is itself a failure" \
  "[external-allowlist]" inject_allowlist_stale
inject_allowlist_no_reason() { contract_edit "$1" 'c["externalIntegrations"][0]["reason"] = ""'; }
expect_catch_fn "an externalIntegrations entry without a reason is refused" \
  "[external-allowlist]" inject_allowlist_no_reason
inject_allowlist_removed() { contract_edit "$1" 'c["externalIntegrations"] = []'; }
expect_catch_fn "without the allowlist entry R3 still flags hugmesh-actions (R3 not narrowed)" \
  "[env-derived] hugmesh-api/api: none of GITHUB_API_BASE_URL is set" inject_allowlist_removed
inject_allowlist_covers_namespace() {   # allowlisting must never excuse a dangling namespace
  inject_actions_new_stale_default "$1" "$2"
  contract_edit "$1" 'c["externalIntegrations"].append({"repo": "hugmesh-actions", "property": "planted.peer.base-url", "default": "http://peer.exampleorg-backend.svc.cluster.local:8080", "reason": "x"})'
}
expect_catch_fn "the allowlist cannot excuse a dangling-namespace default" \
  "[env-derived] hugmesh-api/api: none of PLANTED_PEER_URL is set" inject_allowlist_covers_namespace
inject_actions_unclassified() { contract_edit "$1" 'c["noAgreementRules"] = [r for r in c["noAgreementRules"] if r["name"] != "hugmesh-api"]'; }
expect_catch_fn "hugmesh-api (hugmesh-actions) not classified in the contract is caught" \
  "[coverage] first-party BFF Deployment(s) not classified" inject_actions_unclassified

# (16) THE GUARD'S OWN HONESTY, part 1. If casdoor-init is refactored into a shape the
#      extractor cannot read, the checker must ABORT (rc 2), not report agreement with
#      a value it never actually read.
expect_catch "unreadable casdoor-init shape must abort, not pass vacuously" \
  "[casdoor-source]" "
  python3 - \"\$T\" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]) / 'manifests/casdoor/init-job.yaml'
s = p.read_text(encoding='utf-8')
assert '\n    APPS = {' in s, 'injection anchor not found'
p.write_text(s.replace('\n    APPS = {', '\n    APPLICATIONS = {', 1), encoding='utf-8')
PY
"

# (17) THE GUARD'S OWN HONESTY, part 2 — the one that would have caught the whole
#      "green because it never ran" family. Remove a service checkout and the run must
#      be INCOMPLETE (rc 3), never a pass.
echo "-- guard honesty: absent service sources must be INCOMPLETE, not green --"
rm -rf "${WORK}/src-missing"; cp -r "${WORK}/src-pristine" "${WORK}/src-missing"
rm -rf "${WORK}/src-missing/hugmesh-mod-bff-api"
# Run a STAGED COPY of the checker, so resolve_service_src()'s last-resort candidate
# — `repo_root.parent`, i.e. the directory holding the checker's own repo — is a temp
# dir with no checkouts in it. On a developer box that fallback is the operator's
# sibling-checkout tree, which DOES carry every repo, so the control silently proved
# nothing there and only ever bit in CI. Same checker, same inputs, no fallback.
mkdir -p "${WORK}/fakerepo/tests/scripts"
# The checker imports its sibling service_env_defaults module by name, so the whole
# scripts dir travels — copying the entry point alone dies on ModuleNotFoundError,
# which the assertion below would have read as "not INCOMPLETE" (rc 1, not 3).
cp "$(dirname "${CHECKER}")"/*.py "${WORK}/fakerepo/tests/scripts/"
OUT="$(SERVICE_SRC_ROOT="${WORK}/src-missing" python3 "${WORK}/fakerepo/tests/scripts/$(basename "${CHECKER}")" "${REPO}/specs/cluster" 2>&1)"; HRC=$?
if [ "${HRC}" -eq 3 ] && grep -q "INCOMPLETE" <<<"${OUT}"; then
  neg_ok "a missing service checkout is INCOMPLETE (rc 3), not a silent pass"
else
  neg_bad "a missing service checkout did NOT force INCOMPLETE (rc=${HRC})"
  sed 's/^/        /' <<<"${OUT}" | tail -10
fi

# (18) A LINKED GIT WORKTREE finds the sibling clones beside its MAIN checkout — and a
#      COPY of a worktree does not. Before this, the checker looked only at the
#      worktree's own parent (wherever `git worktree add` put it), so every gate that
#      runs the checker went INCOMPLETE in a worktree although the operator's sibling
#      clones were right there. Hermetic: git's worktree metadata is laid out by hand
#      (the checker reads it without running git), the "siblings" are the staged
#      pristine sources, SERVICE_SRC_ROOT is UNSET for both runs. The copy has the
#      same `.git` file but the admin dir's back-pointer names the REAL worktree, so
#      it must stay INCOMPLETE: inheriting the sibling tree through a copied `.git`
#      file is how a "sources missing" control would silently go green.
echo "-- worktree: siblings beside the MAIN checkout are found; a copied worktree's are not --"
WT_ORG="${WORK}/wt-org"; WT_MAIN="${WT_ORG}/hugmesh-generator"
WT="${WORK}/elsewhere/wt-one"; WT_COPY="${WORK}/elsewhere/wt-copy"
rm -rf "${WT_ORG}" "${WORK}/elsewhere"
cp -r "${WORK}/src-pristine" "${WT_ORG}"
mkdir -p "${WT_MAIN}/.git/worktrees/wt-one" "${WT}/tests/scripts"
printf '%s\n' "${WT}/.git" >"${WT_MAIN}/.git/worktrees/wt-one/gitdir"
printf '../..\n' >"${WT_MAIN}/.git/worktrees/wt-one/commondir"
printf 'gitdir: %s\n' "${WT_MAIN}/.git/worktrees/wt-one" >"${WT}/.git"
cp "$(dirname "${CHECKER}")"/*.py "${WT}/tests/scripts/"
cp -r "${WT}" "${WT_COPY}"
OUT="$(env -u SERVICE_SRC_ROOT python3 "${WT}/tests/scripts/$(basename "${CHECKER}")" "${REPO}/specs/cluster" 2>&1)"; WRC=$?
if [ "${WRC}" -eq 0 ] && grep -qF -- "--   service sources: ${WT_ORG} (" <<<"${OUT}"; then
  neg_ok "a linked worktree resolves the sibling clones beside its main checkout (rc 0)"
else
  neg_bad "a linked worktree did NOT resolve the siblings beside its main checkout (rc=${WRC})"
  sed 's/^/        /' <<<"${OUT}" | tail -10
fi
OUT="$(env -u SERVICE_SRC_ROOT python3 "${WT_COPY}/tests/scripts/$(basename "${CHECKER}")" "${REPO}/specs/cluster" 2>&1)"; WRC=$?
if [ "${WRC}" -eq 3 ] && grep -q "INCOMPLETE" <<<"${OUT}"; then
  neg_ok "a COPY of a worktree (back-pointer names another path) stays INCOMPLETE (rc 3)"
else
  neg_bad "a COPY of a worktree inherited the main checkout's siblings (rc=${WRC})"
  sed 's/^/        /' <<<"${OUT}" | tail -10
fi

# (19) THE JAVA HALF OF THE PACKAGED DEFAULTS (hugmesh-generator#507, finding 26). The
#      yaml-only gate let admin-bff's SessionExchangeConfig.DEFAULT_SELF_HOST (a
#      pre-rebrand host, NXDOMAIN) through because the yaml default was EMPTY and the
#      stale value sat in src/main/java, which the CI job never even checked out. These
#      plant that exact shape, and the neighbouring ones that must NOT trip the rule.
echo "-- the Java half: a stale default in src/main/java must be seen --"
J_ADMIN='hugmesh-admin-bff-api/src/main/java/net/hugmesh/adminbff'
plant_java() {   # <staged service sources> <repo> <relative path under src/<main|test>/java> <body from stdin>
  local f="$1/$2/$3"; mkdir -p "$(dirname "${f}")"; cat > "${f}"
}
# finding 26's exact shape: an EMPTY yaml default, a stale in-cluster FQDN in a Java constant
inject_java_constant() {   # $1 = staged specs/cluster, $2 = staged service sources
  cat >> "$2/hugmesh-admin-bff-api/src/main/resources/application.yml" <<'YAML'

federation-session-exchange:
  self-host: "${FEDERATION_SESSION_EXCHANGE_SELF_HOST:}"
YAML
  plant_java "$2" hugmesh-admin-bff-api src/main/java/net/hugmesh/adminbff/federation/SessionExchangeConfig.java <<'JAVA'
package net.hugmesh.adminbff.federation;
public class SessionExchangeConfig {
    private static final String DEFAULT_SELF_HOST =
            "hugmesh-admin-bff-api.hugmesh-nowhere.svc.cluster.local";
    private final String selfHost;
    public SessionExchangeConfig(String selfHost) { this.selfHost = selfHost; }
    public String selfHost() { return (selfHost == null || selfHost.isBlank()) ? DEFAULT_SELF_HOST : selfHost; }
}
JAVA
}
expect_catch_fn "finding 26: a stale FQDN in a Java constant behind an EMPTY yaml default is caught, naming the file" \
  "SessionExchangeConfig.java:4" inject_java_constant
expect_catch_fn "finding 26: ... and naming the stale host itself" \
  "hugmesh-admin-bff-api.hugmesh-nowhere.svc.cluster.local" inject_java_constant
expect_catch_fn "finding 26: ... and saying the property cannot be derived, so a declaration or a source fix is needed" \
  "javaDefaults entry of service-env-contract.yaml" inject_java_constant

# a @ConfigurationProperties field default: the env var is DERIVED (prefix + nested field + field)
inject_java_configprops() {   # $1 = staged specs/cluster, $2 = staged service sources
  plant_java "$2" hugmesh-wiki-bff-api src/main/java/net/hugmesh/wikibff/planted/PlantedProperties.java <<'JAVA'
package net.hugmesh.wikibff.planted;
@ConfigurationProperties(prefix = "app.planted")
public class PlantedProperties {
    private Peer peer = new Peer();
    public static class Peer {
        private String baseUrl = "http://peer.nowhere-ns.svc.cluster.local:8080";
    }
}
JAVA
}
expect_catch_fn "a stale @ConfigurationProperties field default is caught and the env var to set is DERIVED" \
  "the property app.planted.peer.base-url feeds it, so set APP_PLANTED_PEER_BASEURL" inject_java_configprops
inject_java_configprops_overridden() {
  inject_java_configprops "$1" "$2"
  python3 -c "${PY_ENV}" "$1/manifests/wiki-bff-api/deployment.yaml" hugmesh-wiki-bff-api \
    'env.append({"name": "APP_PLANTED_PEER_BASEURL", "value": "http://peer.hugmesh-backend.svc.cluster.local:8080"})'
}
inject_java_configprops_empty() {
  inject_java_configprops "$1" "$2"
  python3 -c "${PY_ENV}" "$1/manifests/wiki-bff-api/deployment.yaml" hugmesh-wiki-bff-api \
    'env.append({"name": "APP_PLANTED_PEER_BASEURL", "value": ""})'
}
expect_catch_fn "an EMPTY value does not override a stale Java default (same rule as the yaml half)" \
  "[java-default] hugmesh-wiki-bff-api:" inject_java_configprops_empty
expect_clean_fn "the derived env var, set to a real address, overrides it (the rule is not over-firing)" \
  inject_java_configprops_overridden

# the real finding this gate surfaced: PhoneLockProperties' defaults name namespaces that never existed
inject_phonelock_override_removed() {   # $1 = staged specs/cluster
  python3 -c "${PY_ENV}" "$1/manifests/admin-bff-api/deployment.yaml" hugmesh-admin-bff-api \
    'env[:] = [e for e in env if e["name"] != "APP_PHONELOCK_HEADWIND_BASEURL"]'
}
expect_catch_fn "the real tree: without APP_PHONELOCK_HEADWIND_BASEURL the Headwind default (ns hmdm, never created) is caught" \
  "set APP_PHONELOCK_HEADWIND_BASEURL" inject_phonelock_override_removed
inject_phonelock_meshdeny_removed() {
  python3 -c "${PY_ENV}" "$1/manifests/admin-bff-api/deployment.yaml" hugmesh-admin-bff-api \
    'env[:] = [e for e in env if e["name"] != "APP_PHONELOCK_MESHDENY_BASEURL"]'
}
expect_catch_fn "the real tree: without APP_PHONELOCK_MESHDENY_BASEURL the headscale default (ns headscale) is caught" \
  "set APP_PHONELOCK_MESHDENY_BASEURL" inject_phonelock_meshdeny_removed

# what must NOT trip it: comments, test sources, property-key strings, a non-address field
inject_java_comment_only() {
  plant_java "$2" hugmesh-wiki-bff-api src/main/java/net/hugmesh/wikibff/planted/Commented.java <<'JAVA'
package net.hugmesh.wikibff.planted;
/** Once pointed at http://old.nowhere-ns.svc.cluster.local:8080 (pre-rebrand); now overridden. */
public class Commented {
    // private static final String DEFAULT_HOST = "http://old.nowhere-ns.svc.cluster.local:8080";
    /* private String baseUrl = "http://old.nowhere-ns.svc.cluster.local:8080"; */
    private static final String NOT_A_COMMENT = "//a-string-with-slashes";
}
JAVA
}
expect_clean_fn "a stale host that only appears in a COMMENT is not a default" inject_java_comment_only
inject_java_test_source_only() {
  plant_java "$2" hugmesh-wiki-bff-api src/test/java/net/hugmesh/wikibff/planted/FixtureTest.java <<'JAVA'
package net.hugmesh.wikibff.planted;
class FixtureTest { private static final String BASE_URL = "http://fixture.nowhere-ns.svc.cluster.local:8080"; }
JAVA
}
expect_clean_fn "a stale host in src/test/java (a fixture, not what the pod falls back to) is not read" inject_java_test_source_only
inject_java_property_key_strings() {
  plant_java "$2" hugmesh-wiki-bff-api src/main/java/net/hugmesh/wikibff/planted/Keys.java <<'JAVA'
package net.hugmesh.wikibff.planted;
class Keys {
    static final String ISSUERS_PROPERTY = "app.tenancy.issuers";
    static final String BASE_URL_KEY = "spring.liquibase.url";
    static final String EVENT = "wiki.page.publish";
}
JAVA
}
expect_clean_fn "property keys and event names that merely look like hosts are not read as hosts" inject_java_property_key_strings
inject_java_non_address_field() {
  plant_java "$2" hugmesh-wiki-bff-api src/main/java/net/hugmesh/wikibff/planted/Greeting.java <<'JAVA'
package net.hugmesh.wikibff.planted;
class Greeting { static final String WELCOME = "https://stranger.example.org/welcome"; }
JAVA
}
expect_clean_fn "a foreign URL in a field NOT named like an address is out of scope (J2 is name-gated)" inject_java_non_address_field

# a foreign URL in an ADDRESS-named field must be declared, and the declaration is itself gated
inject_java_foreign_url() {
  plant_java "$2" hugmesh-wiki-bff-api src/main/java/net/hugmesh/wikibff/planted/Partner.java <<'JAVA'
package net.hugmesh.wikibff.planted;
class Partner { static final String PARTNER_BASE_URL = "https://api.partner.example.org/v2"; }
JAVA
}
expect_catch_fn "a foreign URL in an address-named Java field is caught and the externalIntegrations route is named" \
  "property 'Partner.java#PARTNER_BASE_URL'" inject_java_foreign_url
inject_java_foreign_url_declared() {
  inject_java_foreign_url "$1" "$2"
  contract_edit "$1" 'c["externalIntegrations"].append({"repo": "hugmesh-wiki-bff-api", "property": "Partner.java#PARTNER_BASE_URL", "default": "https://api.partner.example.org/v2", "reason": "the partner API is the point"})'
}
expect_clean_fn "... and declaring it (repo, File#field, exact default, a reason) makes it pass" inject_java_foreign_url_declared
inject_java_declared_but_gone() {   # a Java entry whose hit no longer exists
  contract_edit "$1" 'c["externalIntegrations"].append({"repo": "hugmesh-wiki-bff-api", "property": "Gone.java#X_URL", "default": "https://gone.example.org", "reason": "was an integration"})'
}
expect_catch_fn "a Java externalIntegrations entry that matches nothing is itself drift" \
  "[external-allowlist]" inject_java_declared_but_gone
inject_java_dangling_allowlisted() {   # the allowlist must never excuse a dangling namespace, in Java either
  inject_java_configprops "$1" "$2"
  contract_edit "$1" 'c["externalIntegrations"].append({"repo": "hugmesh-wiki-bff-api", "property": "PlantedProperties.java#baseUrl", "default": "http://peer.nowhere-ns.svc.cluster.local:8080", "reason": "trying to excuse it"})'
}
expect_catch_fn "the allowlist cannot excuse a dangling-namespace Java default" \
  "[java-default] hugmesh-wiki-bff-api:" inject_java_dangling_allowlisted
inject_real_google_entry_removed() {
  contract_edit "$1" 'c["externalIntegrations"] = [e for e in c["externalIntegrations"] if "GoogleConnectService" not in str(e.get("property"))]'
}
expect_catch_fn "the real tree: without its declaration the Google OAuth endpoint is flagged, not waved through" \
  "GoogleConnectService.java#AUTH_ENDPOINT" inject_real_google_entry_removed

# javaDefaults: the explicit declaration for a default the source cannot derive (a constant)
inject_java_declared_env_set() {
  inject_java_constant "$1" "$2"
  contract_edit "$1" 'c["javaDefaults"] = [{"repo": "hugmesh-admin-bff-api", "file": "SessionExchangeConfig.java", "default": "hugmesh-admin-bff-api.hugmesh-nowhere.svc.cluster.local", "env": "FEDERATION_SESSION_EXCHANGE_SELF_HOST", "reason": "the constant is the fallback for federation-session-exchange.self-host"}]'
  python3 -c "${PY_ENV}" "$1/manifests/admin-bff-api/deployment.yaml" hugmesh-admin-bff-api \
    'env.append({"name": "FEDERATION_SESSION_EXCHANGE_SELF_HOST", "value": "hugmesh-admin-bff-api.hugmesh-backend.svc.cluster.local"})'
}
expect_clean_fn "a javaDefaults entry whose env var the Deployment really sets covers a constant" inject_java_declared_env_set
inject_java_declared_env_unset() {
  inject_java_constant "$1" "$2"
  contract_edit "$1" 'c["javaDefaults"] = [{"repo": "hugmesh-admin-bff-api", "file": "SessionExchangeConfig.java", "default": "hugmesh-admin-bff-api.hugmesh-nowhere.svc.cluster.local", "env": "FEDERATION_SESSION_EXCHANGE_SELF_HOST", "reason": "claims an override that is not there"}]'
}
expect_catch_fn "a javaDefaults entry that names an env var the Deployment does NOT set is not believed" \
  "[java-default] hugmesh-admin-bff-api:" inject_java_declared_env_unset
inject_java_declaration_stale() {
  contract_edit "$1" 'c["javaDefaults"] = [{"repo": "hugmesh-admin-bff-api", "file": "Nothing.java", "default": "http://x.y.svc.cluster.local", "env": "X", "reason": "stale"}]'
}
expect_catch_fn "a javaDefaults entry that matches nothing any more is drift" "[java-allowlist]" inject_java_declaration_stale
inject_java_declaration_no_reason() {
  inject_java_constant "$1" "$2"
  contract_edit "$1" 'c["javaDefaults"] = [{"repo": "hugmesh-admin-bff-api", "file": "SessionExchangeConfig.java", "default": "hugmesh-admin-bff-api.hugmesh-nowhere.svc.cluster.local", "env": "", "reason": ""}]'
}
expect_catch_fn "a javaDefaults entry without a reason is refused" "[java-allowlist]" inject_java_declaration_no_reason

# GUARD HONESTY for the Java half: a service tree whose src/main/java is absent (the old CI
# sparse checkout) must be INCOMPLETE, never a quiet pass over sources nobody read.
echo "-- guard honesty: absent src/main/java must be INCOMPLETE, not green --"
rm -rf "${WORK}/src-nojava"; cp -r "${WORK}/src-pristine" "${WORK}/src-nojava"
rm -rf "${WORK}/src-nojava/hugmesh-admin-bff-api/src/main/java"
OUT="$(SERVICE_SRC_ROOT="${WORK}/src-nojava" python3 "${WORK}/fakerepo/tests/scripts/$(basename "${CHECKER}")" "${REPO}/specs/cluster" 2>&1)"; JRC=$?
if [ "${JRC}" -eq 3 ] && grep -q "INCOMPLETE" <<<"${OUT}" && grep -q "src/main/java" <<<"${OUT}"; then
  neg_ok "a service tree with no src/main/java is INCOMPLETE (rc 3), naming src/main/java"
else
  neg_bad "a missing src/main/java did NOT force INCOMPLETE (rc=${JRC})"
  sed 's/^/        /' <<<"${OUT}" | tail -10
fi

echo
echo "== negative controls: ${NEG_P} passed, ${NEG_F} failed =="
if [ "${NEG_F}" -ne 0 ]; then
  echo "== service env contract: FAIL (the gate itself is not biting) =="
  exit 1
fi
echo "== service env contract: PASS =="
# The verdict, as an exit status and not just a printed word. Reachable only
# when the NEG_F guard above did not fire, so it is behaviour-neutral today —
# it exists so the status stays carried if a later check lands after this line.
[ "${NEG_F}" -eq 0 ]

#!/usr/bin/env bash
# test-managed-services-git-served.sh — proves that the managed-service ops
# gate_backing_services() and its _mgd_* helpers write into the baked
# apps/*.yaml actually reach what ArgoCD renders (Postgres, Casdoor Postgres,
# Kafka, ClickHouse, Velero, and the federation-bundles patch entry, #1478).
#
# Companion to tests/managed-services/test-managed-services-gate.sh, which only
# asserts on the baked copy's TEXT (the op line's `value:`). This suite renders
# the Application the way ArgoCD/argocd-repo-server does — the Application's
# spec.source.kustomize.patches appended to the GIT-served manifests/<dir>
# kustomization.yaml, then a real `kustomize build` — so it proves the VALUE,
# not just the sed, moves. Modelled on tests/scripts/test-eso-remoteref-brand.sh
# section (7)/(7b)/(7d), which did this first for the idp-issuer/idp-jwks ops;
# PR #1070's body named managed Postgres as its "most serious" unfixed finding.
#
# Reuses tests/scripts/lib/idp_issuer_render.py unmodified: it is already
# generic over "whatever ops are in the Application's patches block", so it
# needs no changes to cover the new pg-r2dbc-url/pg-liquibase-url/pg-datasource
# ops added alongside idp-issuer/idp-jwks in the SAME patch list.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILDER="${REPO}/build-x86-host-stage4.sh"
RENDER="${REPO}/tests/scripts/lib/idp_issuer_render.py"
MAN="${REPO}/specs/cluster/manifests"
APPS="${REPO}/specs/cluster/apps"

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }

command -v python3 >/dev/null || { echo "FATAL: python3 missing"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "FATAL: PyYAML missing"; exit 2; }
command -v kustomize >/dev/null 2>&1 || command -v kubectl >/dev/null 2>&1 || {
  echo "FATAL: neither kustomize nor kubectl on PATH -- this suite renders what ArgoCD renders and cannot run without one; refusing to report a pass"; exit 2; }
[ -f "${RENDER}" ] || { echo "FATAL: ${RENDER} missing"; exit 2; }
[ -f "${BUILDER}" ] || { echo "FATAL: ${BUILDER} missing"; exit 2; }

jget() { python3 -c 'import json,sys;d=json.loads(sys.argv[1]);print(d.get(sys.argv[2]) if d.get("error") is None else "ERR:"+str(d["error"]))' "$1" "$2"; }

TMPROOT="$(mktemp -d)"; trap 'rm -rf "${TMPROOT}"' EXIT

# ── Extract the REAL _mgd_rewrite_op (the function under test) + its one
# dependency, from the x86 builder. This suite must exercise the ACTUAL
# production code, not a re-implementation of the sed. ────────────────────────
extract_fn() { awk -v fn="$1" '!p && $0 ~ ("^" fn "\\(\\)[[:space:]]*\\{") { p=1; print; if ($0 ~ /\}[[:space:]]*$/) exit; next } p { print; if ($0 ~ /^\}/) exit }' "${BUILDER}"; }
err() { echo "ERR: $*" >&2; }
for fn in _sed_rep_escape _mgd_rewrite_op; do
  eval "$(extract_fn "${fn}")"
  type "${fn}" >/dev/null 2>&1 || { echo "FATAL: could not extract ${fn}"; exit 2; }
done

echo "== (A) MANAGED POSTGRES: the git-served render moves, not just the baked sed =="
echo "    (gate_backing_services()/_mgd_pg — PR #1070's own 'most serious finding')"

# app|git dir|Deployment name|container|dbname
ROWS=(
  "31-admin-bff-api.yaml|admin-bff-api|hugmesh-admin-bff-api|hugmesh-admin-bff-api|adminbff"
  "37-user-bff-api.yaml|user-bff-api|hugmesh-user-bff-api|hugmesh-user-bff-api|userbff"
  "33-mod-bff-api.yaml|mod-bff-api|hugmesh-mod-bff-api|hugmesh-mod-bff-api|modbff"
  "39-forum-bff-api.yaml|forum-bff-api|hugmesh-forum-bff-api|hugmesh-forum-bff-api|forumbff"
  "34b-wiki-bff-api.yaml|wiki-bff-api|hugmesh-wiki-bff-api|hugmesh-wiki-bff-api|wikibff"
)
MANAGED_EP="my.rds.amazonaws.com:5432"

mk_app() {  # src_app endpoint dbname -> prints path to a mutated copy
    local src="$1" ep="$2" db="$3"
    local out="${TMPROOT}/$(basename "${src}").$$-${RANDOM}"
    cp "${src}" "${out}"
    _mgd_rewrite_op "${out}" pg-r2dbc-url     "r2dbc:postgresql://${ep}/${db}"
    _mgd_rewrite_op "${out}" pg-liquibase-url "jdbc:postgresql://${ep}/${db}"
    printf '%s' "${out}"
}
copy_among_siblings() {  # kust dir, prefix -> a copy that sits among SYMLINKS to the real
    # siblings (the same trick as tests/scripts/lib/idp_issuer_render.py), so a resource such as
    # wiki-bff-api's `../wiki-kiwix` resolves as it does in the repo. Prints the copy's path.
    local dir="$1" pre="$2" base parent home sib
    base="$(basename "${dir}")"; parent="$(cd "$(dirname "${dir}")" && pwd)"
    home="${TMPROOT}/${pre}-${base}"; mkdir -p "${home}"
    for sib in "${parent}"/*; do
        [ "$(basename "${sib}")" = "${base}" ] || ln -sfn "${sib}" "${home}/$(basename "${sib}")"
    done
    rm -rf "${home:?}/${base}"; cp -r "${dir}" "${home}/${base}"
    printf '%s' "${home}/${base}"
}
strip_replacements() {  # kust dir -> no-replacements copy under TMPROOT, prints its path
    local dir="$1"
    local out; out="$(copy_among_siblings "${dir}" nr)"
    python3 - "${out}/kustomization.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
k = yaml.safe_load(open(p))
k.pop("replacements", None)
yaml.safe_dump(k, open(p, "w"), sort_keys=False)
PY
    printf '%s' "${out}"
}
strip_carrier() {  # kust dir -> no-configMapGenerator copy under TMPROOT, prints its path
    local dir="$1"
    local out; out="$(copy_among_siblings "${dir}" nc)"
    python3 - "${out}/kustomization.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
k = yaml.safe_load(open(p))
k.pop("configMapGenerator", None)
yaml.safe_dump(k, open(p, "w"), sort_keys=False)
PY
    printf '%s' "${out}"
}

for row in "${ROWS[@]}"; do
  IFS='|' read -r app dir dep cont db <<<"${row}"
  r2dbc_key="Deployment/${dep}/${cont}/SPRING_R2DBC_URL"
  liq_key="Deployment/${dep}/${cont}/SPRING_LIQUIBASE_URL"
  default_r2dbc="r2dbc:postgresql://${dir%-api}-db.hugmesh-backend.svc.cluster.local:5432/${db}"
  default_liq="jdbc:postgresql://${dir%-api}-db.hugmesh-backend.svc.cluster.local:5432/${db}"
  want_r2dbc="r2dbc:postgresql://${MANAGED_EP}/${db}"
  want_liq="jdbc:postgresql://${MANAGED_EP}/${db}"

  # Default (unmodified Application): byte-identical to the self-hosted literal.
  j="$(python3 "${RENDER}" env "${APPS}/${app}" "${MAN}/${dir}")"
  e="$(jget "${j}" env)"
  [[ "${e}" == *"'${r2dbc_key}': '${default_r2dbc}'"* ]] \
    && ok "${dir}: DEFAULT render keeps the self-hosted SPRING_R2DBC_URL" \
    || bad "${dir}: DEFAULT render SPRING_R2DBC_URL wrong -- ${e}"

  # Managed (op rewritten by the REAL _mgd_rewrite_op): the value MOVES.
  mutapp="$(mk_app "${APPS}/${app}" "${MANAGED_EP}" "${db}")"
  j="$(python3 "${RENDER}" env "${mutapp}" "${MAN}/${dir}")"
  e="$(jget "${j}" env)"
  if [[ "${e}" == *"'${r2dbc_key}': '${want_r2dbc}'"* ]] && [[ "${e}" == *"'${liq_key}': '${want_liq}'"* ]]; then
    ok "${dir}: MANAGED render moves BOTH SPRING_R2DBC_URL + SPRING_LIQUIBASE_URL to ${MANAGED_EP}"
  else
    bad "${dir}: MANAGED render did not move -- ${e}"
  fi

  # NEGATIVE CONTROL (i): the op is applied, but `replacements` is missing from
  # the git-served kustomization.yaml -- the value must NOT move.
  nr="$(strip_replacements "${MAN}/${dir}")"
  j="$(python3 "${RENDER}" env "${mutapp}" "${nr}")"
  e="$(jget "${j}" env)"
  [[ "${e}" == *"'${r2dbc_key}': '${default_r2dbc}'"* ]] \
    && ok "${dir}: control (no replacements) -- stays unmoved" \
    || bad "${dir}: control (no replacements) stays GREEN without it -- it measures nothing (${e})"

  # NEGATIVE CONTROL (ii): the op is applied, but the idp-trust carrier
  # (configMapGenerator) is missing -- kustomize must refuse to build (the
  # replacements source no longer exists), so the render errors rather than
  # silently serving the self-hosted default.
  ncar="$(strip_carrier "${MAN}/${dir}")"
  j="$(python3 "${RENDER}" env "${mutapp}" "${ncar}")"
  erc="$(jget "${j}" error)"
  [[ "${erc}" == ERR:* ]] \
    && ok "${dir}: control (no carrier) -- render refuses to build (replacements source gone)" \
    || bad "${dir}: control (no carrier) built successfully -- it measures nothing"

  # NEGATIVE CONTROL (iii): no op at all (the ORIGINAL unmodified Application)
  # against the real git dir -- already proven by the DEFAULT assertion above,
  # restated here for the same explicit shape as (i)/(ii).
  j="$(python3 "${RENDER}" env "${APPS}/${app}" "${MAN}/${dir}")"
  e="$(jget "${j}" env)"
  [[ "${e}" == *"'${r2dbc_key}': '${default_r2dbc}'"* ]] \
    && ok "${dir}: control (no op) -- stays unmoved" \
    || bad "${dir}: control (no op) moved without an op -- it measures nothing"
done

echo
echo "== (B) MANAGED CASDOOR POSTGRES: the dataSourceName URL moves in the render =="
DSN_RE='dataSourceName = "(postgres://[^"]*)"'
MANAGED_CAS_EP="pg.example.com:5432"
want_dsn="postgres://__CASDOOR_DB_USER__:__CASDOOR_DB_PASSWORD__@${MANAGED_CAS_EP}/casdoor?sslmode=require"
default_dsn="postgres://__CASDOOR_DB_USER__:__CASDOOR_DB_PASSWORD__@casdoor-pg:5432/casdoor?sslmode=disable"

j="$(python3 "${RENDER}" match "${APPS}/05-casdoor.yaml" "${MAN}/casdoor" "${DSN_RE}")"
m="$(jget "${j}" matches)"
[[ "${m}" == "['${default_dsn}']" ]] \
  && ok "casdoor: DEFAULT render keeps the self-hosted dataSourceName" \
  || bad "casdoor: DEFAULT render dataSourceName wrong -- ${m}"

casapp="${TMPROOT}/05-casdoor.yaml.mut"
cp "${APPS}/05-casdoor.yaml" "${casapp}"
_mgd_rewrite_op "${casapp}" pg-datasource "${want_dsn}"
j="$(python3 "${RENDER}" match "${casapp}" "${MAN}/casdoor" "${DSN_RE}")"
m="$(jget "${j}" matches)"
[[ "${m}" == "['${want_dsn}']" ]] \
  && ok "casdoor: MANAGED render moves dataSourceName to the operator endpoint" \
  || bad "casdoor: MANAGED render did not move -- ${m}"

ncar="$(strip_carrier "${MAN}/casdoor")"
j="$(python3 "${RENDER}" match "${casapp}" "${ncar}" "${DSN_RE}")"
erc="$(jget "${j}" error)"
[[ "${erc}" == ERR:* ]] \
  && ok "casdoor: control (no carrier) -- render refuses to build" \
  || bad "casdoor: control (no carrier) built successfully -- it measures nothing"

nr="$(strip_replacements "${MAN}/casdoor")"
j="$(python3 "${RENDER}" match "${casapp}" "${nr}" "${DSN_RE}")"
m="$(jget "${j}" matches)"
[[ "${m}" == "['${default_dsn}']" ]] \
  && ok "casdoor: control (no replacements) -- stays unmoved" \
  || bad "casdoor: control (no replacements) stays GREEN without it -- it measures nothing (${m})"

echo
echo "== (C) MANAGED KAFKA / CLICKHOUSE: the git-served render moves =="
MANAGED_KAFKA_EP="b-1.msk:9098,b-2.msk:9098"
MANAGED_CH_URL="https://xyz.clickhouse.cloud:8443"
MANAGED_CH_HOSTPORT="xyz.clickhouse.cloud:8443"

j="$(python3 "${RENDER}" env "${APPS}/31-admin-bff-api.yaml" "${MAN}/admin-bff-api")"
e="$(jget "${j}" env)"
[[ "${e}" == *"'Deployment/hugmesh-admin-bff-api/hugmesh-admin-bff-api/SPRING_KAFKA_BOOTSTRAP_SERVERS': 'kafka:9092'"* ]] \
  && ok "admin-bff-api: DEFAULT render keeps the self-hosted Kafka bootstrap" \
  || bad "admin-bff-api: DEFAULT render Kafka bootstrap wrong -- ${e}"
[[ "${e}" == *"'Deployment/hugmesh-admin-bff-api/hugmesh-admin-bff-api/CLICKHOUSE_URL': 'http://clickhouse:8123'"* ]] \
  && ok "admin-bff-api: DEFAULT render keeps the self-hosted CLICKHOUSE_URL" \
  || bad "admin-bff-api: DEFAULT render CLICKHOUSE_URL wrong -- ${e}"

kcapp="${TMPROOT}/31-admin-bff-api.yaml.kc"
cp "${APPS}/31-admin-bff-api.yaml" "${kcapp}"
_mgd_rewrite_op "${kcapp}" kafka-bootstrap "${MANAGED_KAFKA_EP}"
_mgd_rewrite_op "${kcapp}" clickhouse-url "${MANAGED_CH_URL}"
j="$(python3 "${RENDER}" env "${kcapp}" "${MAN}/admin-bff-api")"
e="$(jget "${j}" env)"
[[ "${e}" == *"'Deployment/hugmesh-admin-bff-api/hugmesh-admin-bff-api/SPRING_KAFKA_BOOTSTRAP_SERVERS': '${MANAGED_KAFKA_EP}'"* ]] \
  && ok "admin-bff-api: MANAGED render moves SPRING_KAFKA_BOOTSTRAP_SERVERS" \
  || bad "admin-bff-api: MANAGED render Kafka did not move -- ${e}"
[[ "${e}" == *"'Deployment/hugmesh-admin-bff-api/hugmesh-admin-bff-api/CLICKHOUSE_URL': '${MANAGED_CH_URL}'"* ]] \
  && ok "admin-bff-api: MANAGED render moves CLICKHOUSE_URL" \
  || bad "admin-bff-api: MANAGED render CLICKHOUSE_URL did not move -- ${e}"

nr="$(strip_replacements "${MAN}/admin-bff-api")"
j="$(python3 "${RENDER}" env "${kcapp}" "${nr}")"
e="$(jget "${j}" env)"
[[ "${e}" == *"'Deployment/hugmesh-admin-bff-api/hugmesh-admin-bff-api/SPRING_KAFKA_BOOTSTRAP_SERVERS': 'kafka:9092'"* ]] \
  && ok "admin-bff-api: control (no replacements) Kafka -- stays unmoved" \
  || bad "admin-bff-api: control (no replacements) Kafka stays GREEN without it (${e})"

ncar="$(strip_carrier "${MAN}/admin-bff-api")"
j="$(python3 "${RENDER}" env "${kcapp}" "${ncar}")"
erc="$(jget "${j}" error)"
[[ "${erc}" == ERR:* ]] \
  && ok "admin-bff-api: control (no carrier) Kafka/ClickHouse -- render refuses to build" \
  || bad "admin-bff-api: control (no carrier) built successfully -- it measures nothing"

DSN_RE2='dsn: "(clickhouse://[^"]*)"'
j="$(python3 "${RENDER}" match "${APPS}/36-observability.yaml" "${MAN}/observability" "${DSN_RE2}")"
m="$(jget "${j}" matches)"
[[ "${m}" == "['clickhouse://snap:\${CLICKHOUSE_PASSWORD}@clickhouse.hugmesh-backend.svc.cluster.local:9000/uptrace?sslmode=disable']" ]] \
  && ok "observability: DEFAULT render keeps the self-hosted ch.dsn" \
  || bad "observability: DEFAULT render ch.dsn wrong -- ${m}"

obsapp="${TMPROOT}/36-observability.yaml.mut"
cp "${APPS}/36-observability.yaml" "${obsapp}"
_mgd_rewrite_op "${obsapp}" clickhouse-dsn-line "  dsn: \"clickhouse://snap:\${CLICKHOUSE_PASSWORD}@${MANAGED_CH_HOSTPORT}/uptrace?sslmode=disable\""
j="$(python3 "${RENDER}" match "${obsapp}" "${MAN}/observability" "${DSN_RE2}")"
m="$(jget "${j}" matches)"
[[ "${m}" == "['clickhouse://snap:\${CLICKHOUSE_PASSWORD}@${MANAGED_CH_HOSTPORT}/uptrace?sslmode=disable']" ]] \
  && ok "observability: MANAGED render moves ch.dsn to the operator endpoint" \
  || bad "observability: MANAGED render ch.dsn did not move -- ${m}"

ncar2="$(strip_carrier "${MAN}/observability")"
j="$(python3 "${RENDER}" match "${obsapp}" "${ncar2}" "${DSN_RE2}")"
erc="$(jget "${j}" error)"
[[ "${erc}" == ERR:* ]] \
  && ok "observability: control (no carrier) -- render refuses to build" \
  || bad "observability: control (no carrier) built successfully -- it measures nothing"

nr2="$(strip_replacements "${MAN}/observability")"
j="$(python3 "${RENDER}" match "${obsapp}" "${nr2}" "${DSN_RE2}")"
m="$(jget "${j}" matches)"
[[ "${m}" == "['clickhouse://snap:\${CLICKHOUSE_PASSWORD}@clickhouse.hugmesh-backend.svc.cluster.local:9000/uptrace?sslmode=disable']" ]] \
  && ok "observability: control (no replacements) -- stays unmoved" \
  || bad "observability: control (no replacements) stays GREEN without it -- it measures nothing (${m})"

echo
echo "== (D) MANAGED VELERO OBJECT STORE: the git-served render moves =="
j="$(python3 "${RENDER}" env "${APPS}/56-velero-config.yaml" "${MAN}/velero")"
err="$(jget "${j}" error)"
[ "${err}" = "None" ] && ok "velero: DEFAULT render builds cleanly" || bad "velero: DEFAULT render errored -- ${err}"

vapp="${TMPROOT}/56-velero-config.yaml.mut"
cp "${APPS}/56-velero-config.yaml" "${vapp}"
_mgd_rewrite_op "${vapp}" velero-bucket "my-managed-bucket"
_mgd_rewrite_op "${vapp}" velero-region "eu-west-1"
_mgd_rewrite_op "${vapp}" velero-s3-url ""
res="$(python3 - "${vapp}" "${MAN}/velero" <<'PYEOF'
import sys
sys.path.insert(0, "tests/scripts/lib")
import idp_issuer_render as r
patches = r.app_patches(sys.argv[1])
text, err = r.build(sys.argv[2], patches)
if err:
    print("ERR", err); sys.exit(0)
import yaml
docs = [d for d in yaml.safe_load_all(text) if d and d.get("kind") == "BackupStorageLocation"]
bsl = docs[0]
ok1 = bsl["spec"]["objectStorage"]["bucket"] == "my-managed-bucket"
ok2 = bsl["spec"]["config"]["region"] == "eu-west-1"
ok3 = bsl["spec"]["config"].get("s3Url", None) == ""
print("MOVED" if (ok1 and ok2 and ok3) else "NOT-MOVED")
PYEOF
)"
[ "${res}" = "MOVED" ] \
  && ok "velero: MANAGED render moves bucket/region/s3Url to the operator endpoint" \
  || bad "velero: MANAGED render did not move -- ${res}"

nr="$(strip_replacements "${MAN}/velero")"
res="$(python3 - "${vapp}" "${nr}" <<'PYEOF'
import sys
sys.path.insert(0, "tests/scripts/lib")
import idp_issuer_render as r
patches = r.app_patches(sys.argv[1])
text, err = r.build(sys.argv[2], patches)
if err:
    print("ERR", err); sys.exit(0)
import yaml
docs = [d for d in yaml.safe_load_all(text) if d and d.get("kind") == "BackupStorageLocation"]
bsl = docs[0]
print("DEFAULT" if bsl["spec"]["objectStorage"]["bucket"] == "hugmesh-backups" else "MOVED")
PYEOF
)"
[ "${res}" = "DEFAULT" ] \
  && ok "velero: control (no replacements) -- stays unmoved" \
  || bad "velero: control (no replacements) stays GREEN without it -- it measures nothing (${res})"

ncar="$(strip_carrier "${MAN}/velero")"
j="$(python3 "${RENDER}" env "${vapp}" "${ncar}")"
erc="$(jget "${j}" error)"
[[ "${erc}" == ERR:* ]] \
  && ok "velero: control (no carrier) -- render refuses to build" \
  || bad "velero: control (no carrier) built successfully -- it measures nothing"

echo
echo "== (E) MANAGED FEDERATION BUNDLES: a patch entry ADDS the S3 env in the render (#1478) =="
# Unlike (A)-(D) there is no carrier to move: the git-served deployment has no
# APP_BUNDLES_S3_* env at all. _mgd_fed_bundles inserts a whole strategic-merge
# patch entry into the baked Application, only when the service is selected.
for fn in _mgd_die _mgd_rewrite_env _mgd_insert_patch _mgd_fed_bundles; do
  eval "$(extract_fn "${fn}")"
  type "${fn}" >/dev/null 2>&1 || { echo "FATAL: could not extract ${fn}"; exit 2; }
done
FKEY="Deployment/hugmesh-federation-api/hugmesh-federation-api"
FED_APP="${APPS}/29-federation-api.yaml"
FED_DIR="${MAN}/federation-api"

j="$(python3 "${RENDER}" env "${FED_APP}" "${FED_DIR}")"
e="$(jget "${j}" env)"
if [[ "${e}" == *"'${FKEY}/APP_BUNDLES_STORAGE': 'filesystem'"* ]] && [[ "${e}" != *"APP_BUNDLES_S3_"* ]]; then
  ok "federation-api: DEFAULT render keeps filesystem storage and carries no APP_BUNDLES_S3_* env"
else
  bad "federation-api: DEFAULT render wrong -- ${e}"
fi

ftree="${TMPROOT}/fedtree"; mkdir -p "${ftree}/apps" "${ftree}/manifests/federation-api"
cp "${FED_APP}" "${ftree}/apps/"; cp "${FED_DIR}/deployment.yaml" "${ftree}/manifests/federation-api/"
pristine="$(sha256sum < "${ftree}/apps/29-federation-api.yaml")"
MANAGED_FEDERATION_BUNDLES_REGION=eu-west-1 _mgd_fed_bundles "${ftree}" 'fed-bkt@https://s3.example.com'
MANAGED_FEDERATION_BUNDLES_REGION=eu-west-1 _mgd_fed_bundles "${ftree}" 'fed-bkt@https://s3.example.com'
fapp="${ftree}/apps/29-federation-api.yaml"
[ "$(grep -c 'MANAGED FEDERATION BUNDLES (' "${fapp}")" = 1 ] \
  && ok "federation-api: the patch entry is inserted once (a second call is a no-op)" \
  || bad "federation-api: the patch entry is not inserted exactly once"

j="$(python3 "${RENDER}" env "${fapp}" "${FED_DIR}")"
e="$(jget "${j}" env)"
if [[ "${e}" == *"'${FKEY}/APP_BUNDLES_STORAGE': 's3'"* ]] \
  && [[ "${e}" == *"'${FKEY}/APP_BUNDLES_S3_BUCKET': 'fed-bkt'"* ]] \
  && [[ "${e}" == *"'${FKEY}/APP_BUNDLES_S3_ENDPOINT': 'https://s3.example.com'"* ]] \
  && [[ "${e}" == *"'${FKEY}/APP_BUNDLES_S3_REGION': 'eu-west-1'"* ]]; then
  ok "federation-api: MANAGED render flips storage to s3 and adds bucket, endpoint and region"
else
  bad "federation-api: MANAGED render did not move -- ${e}"
fi

# NEGATIVE CONTROL (i): the same entry aimed at another Deployment name must
# leave the render unmoved (or refuse to build) -- the target is load-bearing.
wapp="${TMPROOT}/29-federation-api.wrongtarget"
sed 's/kind: Deployment, name: hugmesh-federation-api }/kind: Deployment, name: hugmesh-federation-api-nope }/' "${fapp}" > "${wapp}"
j="$(python3 "${RENDER}" env "${wapp}" "${FED_DIR}")"
e="$(jget "${j}" env)"
if [[ "${e}" == ERR:* ]] || { [[ "${e}" == *"'${FKEY}/APP_BUNDLES_STORAGE': 'filesystem'"* ]] && [[ "${e}" != *"APP_BUNDLES_S3_"* ]]; }; then
  ok "federation-api: control (wrong target) -- stays unmoved"
else
  bad "federation-api: control (wrong target) still moved -- it measures nothing (${e})"
fi

# NEGATIVE CONTROL (ii): an entry with the bucket line dropped must not render
# a bucket -- the values come from the inserted patch, nothing else.
napp="${TMPROOT}/29-federation-api.nobucket"
grep -v 'name: APP_BUNDLES_S3_BUCKET' "${fapp}" > "${napp}"
j="$(python3 "${RENDER}" env "${napp}" "${FED_DIR}")"
e="$(jget "${j}" env)"
[[ "${e}" != *"APP_BUNDLES_S3_BUCKET"* ]] \
  && ok "federation-api: control (bucket line dropped) -- no bucket in the render" \
  || bad "federation-api: control (bucket line dropped) still renders a bucket (${e})"

# The unselected Application stays byte-identical: a fresh copy that never saw
# _mgd_fed_bundles is the default, and the scratch copy started from it.
[ "$(sha256sum < "${FED_APP}")" = "${pristine}" ] \
  && ok "federation-api: the committed Application is untouched (default render unchanged)" \
  || bad "federation-api: the committed Application changed"

echo
echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]

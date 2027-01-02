#!/usr/bin/env bash
# Guard: the offline wiki reader of a Docker mesh (#1607, tests/stack/compose.wiki-offline.yaml) is on
# by default and WIKI_OFFLINE=0 leaves it out; its database login is the cluster's, read-only; its
# kiwix-serve is the cluster's pinned image; each brand reads only its own snapshot, picked by Host;
# a swapped snapshot is served without a restart of the container; the download and the health
# port read the same brand map; and the fe-gateway sends
# /wiki/offline/** to it ahead of every other route, with the Host unchanged.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "${HERE}/../.." && pwd)"
tmp="$(mktemp -d)"; serve_pid=0; trap '[ "${serve_pid}" = 0 ] || kill -- "-${serve_pid}" 2>/dev/null; rm -rf "${tmp}"' EXIT
fail=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }
W="${HERE}/wiki-offline"
JOB="${ROOT}/specs/cluster/manifests/wiki-bff-api/wiki-snapshot-db-role-job.yaml"
KUST="${ROOT}/specs/cluster/manifests/wiki-kiwix/kustomization.yaml"

# ── the login: the cluster Job's SQL, word for word ─────────────────────────────────────────
awk '/<<.SQL.$/{f=1;next} f&&/^[[:space:]]*SQL$/{f=0} f' "${JOB}" | sed 's/^[[:space:]]*//' > "${tmp}/job.sql"
grep -v '^--' "${W}/db-role.sql" | sed 's/^[[:space:]]*//' > "${tmp}/docker.sql"
check "the cluster Job's SQL was found" "[ \$(wc -l < '${tmp}/job.sql') -gt 10 ]"
check "db-role.sql is the cluster Job's SQL" "diff -u '${tmp}/job.sql' '${tmp}/docker.sql' > '${tmp}/sql.diff'" || cat "${tmp}/sql.diff"
check "the login stays read-only" "grep -q 'default_transaction_read_only = on' '${W}/db-role.sql'"

# ── kiwix-serve: the cluster's pin ────────────────────────────────────────────────────────────
pin="$(sed -nE 's/.*name: ghcr.io\/kiwix\/kiwix-serve,.*newTag: "([^"]+)", digest: (sha256:[0-9a-f]{64}).*/\1@\2/p' "${KUST}")"
check "the cluster's kiwix-serve pin was found" "[ -n '${pin}' ]"
check "the reader's image is the cluster's kiwix-serve, tag and digest" "grep -qx 'FROM ghcr.io/kiwix/kiwix-serve:${pin}' '${W}/Dockerfile'"

# ── make: on by default, WIKI_OFFLINE=0 leaves it out, down reaps it ───────────────────────────
mk() { make -n -C "${ROOT}" --no-print-directory "$@" 2>/dev/null; }
mk stack-up DOMAIN=x.test > "${tmp}/on"
mk stack-up DOMAIN=x.test WIKI_OFFLINE=0 > "${tmp}/off0"
mk stack-up DOMAIN=x.test WIKI_OFFLINE= > "${tmp}/offempty"
check "a plain stack-up builds and starts the reader" "[ \$(grep -c -- '--profile wiki-offline' '${tmp}/on') -ge 2 ]"
check "WIKI_OFFLINE=0 leaves it out" "! grep -q -- '--profile wiki-offline' '${tmp}/off0'"
check "WIKI_OFFLINE= leaves it out" "! grep -q -- '--profile wiki-offline' '${tmp}/offempty'"
# #1607 item 4: the mesh's default schedule and size cap reach compose (the Studio sets all three)
mk stack-up DOMAIN=x.test WIKI_OFFLINE_HOUR=22 WIKI_OFFLINE_KEEP=5 WIKI_OFFLINE_MAX_BYTES=1073741824 > "${tmp}/sched"
check "stack-up hands compose the default hour, kept count and cap" \
  "grep -q \"WIKI_OFFLINE_HOUR='22' WIKI_OFFLINE_KEEP='5'\" '${tmp}/sched' && grep -q \"WIKI_OFFLINE_MAX_BYTES='1073741824'\" '${tmp}/sched'"
check "a plain stack-up hands the old schedule and a 5 GiB cap" \
  "grep -q \"WIKI_OFFLINE_HOUR='3' WIKI_OFFLINE_KEEP='3'\" '${tmp}/on' && grep -q \"WIKI_OFFLINE_MAX_BYTES='5368709120'\" '${tmp}/on'"
for goal in stack-down stack-halt stack-clean; do
  mk "${goal}" WIKI_OFFLINE=0 > "${tmp}/${goal}"
  check "${goal} reaps the reader even when this run has it off" "grep -q -- '--profile wiki-offline' '${tmp}/${goal}'"
done

# ── compose: what each container may reach ──────────────────────────────────────────────────
if docker compose version > /dev/null 2>&1; then
  for k in $(awk -F'\t' '!/^#/ && NF>1 {print $1}' "${HERE}/stack-db-passwords.tsv") \
           $(grep -ohE '\$\{[A-Z0-9_]+:\?' "${HERE}"/compose*.yaml | tr -d '${:?' | sort -u); do export "${k}=x"; done
  export WIKI_BFF_DB_PASSWORD=owner-secret APP_TENANCY_HOSTS='b.test=brandb'
  export WIKI_OFFLINE_HOUR=22 WIKI_OFFLINE_KEEP=5 WIKI_OFFLINE_MAX_BYTES=1073741824
  docker compose -f "${HERE}/compose.local.yaml" --profile wiki-offline config --format json \
    wiki-snapshot-init wiki-snapshot wiki-offline hugmesh-wiki-bff-api > "${tmp}/c.json" 2> "${tmp}/c.err" || cat "${tmp}/c.err"
  docker compose -f "${HERE}/compose.local.yaml" config --services > "${tmp}/plain.txt" 2>/dev/null
  check "without the profile none of the three is started" "! grep -qE '^(wiki-snapshot-init|wiki-snapshot|wiki-offline)\$' '${tmp}/plain.txt'"
  check "each container reaches only what it needs" "python3 -I - '${tmp}/c.json' <<'P'
import json,sys
s=json.load(open(sys.argv[1]))['services']
init, job, door = s['wiki-snapshot-init'], s['wiki-snapshot'], s['wiki-offline']
for n in ('wiki-snapshot-init','wiki-snapshot','wiki-offline'):
    x=s[n]
    assert x.get('profiles')==['wiki-offline'], n
    assert not x.get('ports'), n+' publishes a port'
assert init['environment']['PGUSER']=='wikibff' and init['environment']['PGPASSWORD']=='owner-secret'
assert job['environment']['PGUSER']=='wikibff_snapshot' and 'PGPASSWORD' not in job['environment']
assert 'owner-secret' not in json.dumps(job) and 'owner-secret' not in json.dumps(door)
assert job['user']=='10001:10001' and job['depends_on']['wiki-snapshot-init']['condition']=='service_completed_successfully'
assert {v['target']:v.get('read_only',False) for v in job['volumes']}=={'/login':True,'/snapshots':False}
assert [(v['target'],v.get('read_only',False)) for v in door['volumes']]==[('/snapshots',True)]
assert door['read_only'] is True and door['cap_drop']==['ALL']
assert door['environment']['APP_TENANCY_HOSTS']=='b.test=brandb'
assert 'PG' not in ''.join(door['environment'])
# #1607 item 4: the job and the wiki BFF read the same mesh defaults and cap
je, be = job['environment'], s['hugmesh-wiki-bff-api']['environment']
assert (je['WIKI_SNAPSHOT_DEFAULT_HOUR'], je['WIKI_SNAPSHOT_KEEP'], je['WIKI_SNAPSHOT_MAX_BYTES']) == ('22', '5', '1073741824'), je
assert (be['APP_WIKI_OFFLINE_DEFAULT_NIGHTLY_HOUR_UTC'], be['APP_WIKI_OFFLINE_DEFAULT_KEEP'],
        be['APP_WIKI_OFFLINE_SIZE_CAP_BYTES']) == ('22', '5', '1073741824'), be
P"
else
  echo "skip: no docker compose here"
fi

# ── the fe-gateway route ────────────────────────────────────────────────────────────────────
check "the fe-gateway's first route sends /wiki/offline/** to the reader with the Host unchanged" "python3 -I - '${HERE}/gateway-routes/fe/application-routes.yml' <<'P'
import sys,yaml
r=yaml.safe_load(open(sys.argv[1]))['spring']['cloud']['gateway']['server']['webflux']['routes']
first=r[0]
assert first['id']=='wiki-offline' and first['uri']=='http://wiki-offline:8080', first
assert first['predicates']==['Path=/wiki/offline/**'] and first['filters']==['PreserveHostHeader'], first
assert sum(1 for x in r if 'wiki-offline' in x['uri'])==1
P"

# ── serve.sh: one brand per Host, the default for the rest ──────────────────────────────────
conf() { WIKI_OFFLINE_RUN="${tmp}/run" WIKI_OFFLINE_CONFIG_ONLY=1 APP_TENANCY_HOSTS="$1" sh "${W}/serve.sh" && cat "${tmp}/run/nginx/nginx.conf"; }
conf 'Brand-B.Test=brandb, c.test = shop ,bad host=x,noequals,evil.test=../up,d.test=brandb' > "${tmp}/n.conf"
check "a listed host reads its brand, an unlisted one the default brand" \
  "grep -q '^ *default b_default;' '${tmp}/n.conf' && grep -q '^ *brand-b.test b_brandb;' '${tmp}/n.conf' && grep -q '^ *c.test b_shop;' '${tmp}/n.conf' && grep -q '^ *d.test b_brandb;' '${tmp}/n.conf'"
check "a host or brand that is not a plain name is dropped" "! grep -qE 'bad|noequals|evil|\\.\\./' '${tmp}/n.conf'"
check "each brand has one server of its own" \
  "[ \"\$(awk '/map \\\$wiki_brand \\\$wiki_upstream/,/}/' '${tmp}/n.conf' | grep -oE 'b_[a-z]+ 127.0.0.1:[0-9]+' | sort)\" = \"\$(printf 'b_brandb 127.0.0.1:9101\nb_default 127.0.0.1:9100\nb_shop 127.0.0.1:9102')\" ]"
check "a brand with no server is refused, not sent to another" "grep -q 'default \"\";' '${tmp}/n.conf' && grep -q 'if (\$wiki_upstream = \"\") { return 404; }' '${tmp}/n.conf'"
check "only /wiki/offline/ is served" "grep -q 'location / { return 404; }' '${tmp}/n.conf'"
check "the download hands out only the Host's brand's current snapshot, as a file" \
  "grep -q 'location = /wiki/offline/download {' '${tmp}/n.conf' && grep -q 'alias /snapshots/\$wiki_brand_name/current.zim;' '${tmp}/n.conf' && grep -q 'filename=\"wiki-\$wiki_brand_name.zim\"' '${tmp}/n.conf'"
check "the download answers 503 before the first snapshot" "grep -q 'if (!-f /snapshots/\$wiki_brand_name/current.zim) { return 503' '${tmp}/n.conf'"
check "the brand's folder name is the map's b_ value without its prefix" "grep -q '\"~^b_(?<name>\[a-z0-9\]\[a-z0-9.-\]\*)\$\" \$name;' '${tmp}/n.conf'"
check "the health port answers per brand and serves no page" \
  "grep -q 'listen 8081;' '${tmp}/n.conf' && grep -q 'return 404 \"not_built' '${tmp}/n.conf' && grep -q 'return 503 \"down' '${tmp}/n.conf' && [ \$(awk '/listen 8081;/,0' '${tmp}/n.conf' | grep -c 'location') -eq 4 ]"
check "the health port knows every brand's server, and only those" \
  "[ \"\$(awk '/map \"b_\\\$ready_brand\"/,/}/' '${tmp}/n.conf' | grep -oE 'b_[a-z]+ 127.0.0.1:[0-9]+' | sort)\" = \"\$(printf 'b_brandb 127.0.0.1:9101\nb_default 127.0.0.1:9100\nb_shop 127.0.0.1:9102')\" ]"

# ── serve.sh: a brand's kiwix-serve gets only its own file, and a swapped link is picked up ─
mkdir -p "${tmp}/bin" "${tmp}/snap/default" "${tmp}/snap/brandb"
printf '#!/bin/sh\nexec sleep 600\n' > "${tmp}/bin/nginx"
printf '#!/bin/sh\necho "$*" >> "%s/kiwix.log"\nexec sleep 600\n' "${tmp}" > "${tmp}/bin/kiwix-serve"
chmod +x "${tmp}/bin/nginx" "${tmp}/bin/kiwix-serve"
: > "${tmp}/snap/default/a.zim"; : > "${tmp}/snap/default/b.zim"
ln -s a.zim "${tmp}/snap/default/current.zim"
PATH="${tmp}/bin:${PATH}" WIKI_OFFLINE_RUN="${tmp}/run2" WIKI_OFFLINE_SNAPSHOTS="${tmp}/snap" WIKI_OFFLINE_POLL_SECONDS=1 \
  APP_TENANCY_HOSTS='b.test=brandb' setsid sh "${W}/serve.sh" > "${tmp}/serve.out" 2>&1 &
serve_pid=$!
sleep 3
check "the default brand is served from its own file only" "grep -qx -- '--address=127.0.0.1 --port=9100 --urlRootLocation=/wiki/offline ${tmp}/snap/default/current.zim' '${tmp}/kiwix.log'"
check "a brand with no snapshot yet starts no server" "! grep -q 'snap/brandb' '${tmp}/kiwix.log'"
ln -sfn b.zim "${tmp}/snap/default/current.zim"
sleep 3
check "a swapped snapshot starts that brand's server again" "[ \$(grep -c 'snap/default' '${tmp}/kiwix.log') -eq 2 ] && grep -q 'serving default from b.zim' '${tmp}/serve.out'"
kill -- "-${serve_pid}" 2>/dev/null; serve_pid=0
exit "${fail}"

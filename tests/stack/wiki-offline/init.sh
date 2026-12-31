#!/bin/sh
# init.sh — the offline wiki reader's one-shot set-up on a Docker mesh (hugmesh-generator#1607),
# run by the wiki-snapshot-init service (tests/stack/compose.wiki-offline.yaml) at every start.
#
#  1. Waits for the wiki's tables: wiki-bff's Liquibase creates them when it starts.
#  2. Gives the snapshot job its read-only login (db-role.sql, the cluster Job's SQL) with a
#     new random password, and writes that password to a pgpass file only the job can read.
#     The password never leaves the two containers' shared volume and is new at every start.
#  3. Makes the snapshots volume writable by the job's uid (10001).
#
# Runs as root in postgres:16-alpine; PGHOST/PGUSER/PGPASSWORD are the database owner's.
set -eu

SNAP_UID=10001
LOGIN_DIR="${WIKI_OFFLINE_LOGIN_DIR:-/login}"
SNAPSHOT_DIR="${WIKI_OFFLINE_SNAPSHOT_DIR:-/snapshots}"
WAIT_SECONDS="${WIKI_OFFLINE_WAIT_SECONDS:-1200}"

has() { [ "$(psql -X -At -c "SELECT to_regclass('public.$1') IS NOT NULL" 2>/dev/null)" = t ]; }

waited=0
until has wiki_page && has wiki_attachment; do
  if [ "${waited}" -ge "${WAIT_SECONDS}" ]; then
    echo "[wiki-snapshot-init] the wiki's tables did not appear in ${WAIT_SECONDS}s: is hugmesh-wiki-bff-api running?" >&2
    exit 1
  fi
  sleep 5; waited=$((waited + 5))
done
# wiki_snapshot_state comes in the same migration run; give it a moment, then go on without it
# (an older wiki-bff: the job then builds every brand once a night).
i=0
until has wiki_snapshot_state || [ "${i}" -ge 12 ]; do sleep 5; i=$((i + 1)); done

pw="$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 40)"
[ "${#pw}" -eq 40 ] || { echo "[wiki-snapshot-init] could not make a password" >&2; exit 1; }
psql -X -q -v ON_ERROR_STOP=1 -v snap_pw="${pw}" -f "$(dirname "$0")/db-role.sql"

umask 077
printf '%s:%s:%s:%s:%s\n' "${PGHOST}" "${PGPORT:-5432}" "${PGDATABASE}" wikibff_snapshot "${pw}" > "${LOGIN_DIR}/pgpass.new"
chown "${SNAP_UID}:${SNAP_UID}" "${LOGIN_DIR}/pgpass.new"
chmod 0600 "${LOGIN_DIR}/pgpass.new"
mv "${LOGIN_DIR}/pgpass.new" "${LOGIN_DIR}/pgpass"
chown "${SNAP_UID}:${SNAP_UID}" "${SNAPSHOT_DIR}"
echo "[wiki-snapshot-init] read-only role wikibff_snapshot is in place"

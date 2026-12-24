#!/usr/bin/env bash
# 90-citus.sh — OPT-IN Citus sharding for home-bff-db. NO-OP by default.
# Gated on a Citus-enabled image (citusdata/citus:12-pg16) + SHARDING_CITUS=on.
# Tables are Liquibase-owned (created at APP boot, not initdb), so the actual
# create_distributed_table() is a POST-migration step; this only enables the
# extension when opted in. See docs/POSTGRES-HARDENING.md.
#
# Shard key: domain — every row is domain-scoped. Distribution is a DEFERRED
# post-migration step.
set -euo pipefail

if [ "${SHARDING_CITUS:-off}" != "on" ]; then
  echo "[home-bff initdb] SHARDING_CITUS!=on — single-node (no Citus). Default path."
  return 0 2>/dev/null || exit 0  # this file is sourced, so exit would stop the container
fi

echo "[home-bff initdb] SHARDING_CITUS=on — enabling Citus extension (distribution is a POST-migration step)"
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname "${POSTGRES_DB}" <<'SQL'
CREATE EXTENSION IF NOT EXISTS citus;
SQL

cat <<'NOTE'
[home-bff initdb] Citus enabled. AFTER the app's first Liquibase migration, run
ONCE (one-shot Job) to distribute by domain. NOTE: Citus requires the distribution
column in every UNIQUE/PK constraint, so building (PK `id`) needs its PK widened to
include domain first (a DEFERRED app change).
See docs/POSTGRES-HARDENING.md for shard-key rationale + scaling to Citus workers.
NOTE

#!/usr/bin/env bash
# 10-roles.sh — home-bff-db. Create the dedicated NON-OWNER application login role
# `homebff_app` (own password from env) with runtime DML only. The OWNER role
# (POSTGRES_USER "homebff") stays DDL/Liquibase-only. Runs after 00-hardening.sql
# against the "homebff" DB. See docs/POSTGRES-HARDENING.md.
set -euo pipefail
: "${POSTGRES_DB:?}" "${POSTGRES_USER:?}"

if [ -z "${HOMEBFF_APP_PASSWORD:-}" ]; then
  echo "FATAL: HOMEBFF_APP_PASSWORD is empty — refusing to create a passwordless app role" >&2
  exit 1
fi

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
  -v app_pw="$HOMEBFF_APP_PASSWORD" <<'SQL'
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'homebff_app') THEN
    CREATE ROLE homebff_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT CONNECTION LIMIT 20;
  END IF;
END
$$;
ALTER ROLE homebff_app WITH PASSWORD :'app_pw';

GRANT CONNECT ON DATABASE homebff TO homebff_app;
GRANT USAGE  ON SCHEMA  public     TO homebff_app;   -- NO CREATE

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES    IN SCHEMA public TO homebff_app;
GRANT USAGE, SELECT, UPDATE          ON ALL SEQUENCES IN SCHEMA public TO homebff_app;

ALTER DEFAULT PRIVILEGES FOR ROLE homebff IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO homebff_app;
ALTER DEFAULT PRIVILEGES FOR ROLE homebff IN SCHEMA public
  GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO homebff_app;
SQL

echo "[home-bff initdb] created least-privilege app role homebff_app (owner stays DDL-only)"

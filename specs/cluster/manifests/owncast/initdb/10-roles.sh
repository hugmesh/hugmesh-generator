#!/usr/bin/env bash
# 10-roles.sh — hugmesh-owncast-db. Create the dedicated NON-OWNER application login role
# `owncast_bff_app` (own password from env) with runtime DML only. The OWNER role
# (POSTGRES_USER "owncast_bff") stays DDL/Liquibase-only. Runs after 00-hardening.sql
# against the "owncast_bff" DB. See docs/POSTGRES-HARDENING.md.
set -euo pipefail
: "${POSTGRES_DB:?}" "${POSTGRES_USER:?}"

if [ -z "${APP_ROLE_PASSWORD:-}" ]; then
  echo "FATAL: APP_ROLE_PASSWORD is empty — refusing to create a passwordless app role" >&2
  exit 1
fi

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
  -v app_pw="$APP_ROLE_PASSWORD" <<'SQL'
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'owncast_bff_app') THEN
    CREATE ROLE owncast_bff_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT CONNECTION LIMIT 20;
  END IF;
END
$$;
ALTER ROLE owncast_bff_app WITH PASSWORD :'app_pw';

GRANT CONNECT ON DATABASE owncast_bff TO owncast_bff_app;
GRANT USAGE  ON SCHEMA  public     TO owncast_bff_app;   -- NO CREATE

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES    IN SCHEMA public TO owncast_bff_app;
GRANT USAGE, SELECT, UPDATE          ON ALL SEQUENCES IN SCHEMA public TO owncast_bff_app;

ALTER DEFAULT PRIVILEGES FOR ROLE owncast_bff IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO owncast_bff_app;
ALTER DEFAULT PRIVILEGES FOR ROLE owncast_bff IN SCHEMA public
  GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO owncast_bff_app;
SQL

echo "[hugmesh-owncast-db initdb] created least-privilege app role owncast_bff_app (owner stays DDL-only)"

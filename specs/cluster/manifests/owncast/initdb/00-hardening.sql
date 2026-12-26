-- 00-hardening.sql — hugmesh-owncast-db. Runs FIRST as the owner (POSTGRES_USER
-- "owncast_bff") against the fresh "owncast_bff" DB. General Postgres hardening; the
-- least-privilege app login role + grants are in 10-roles.sh.
-- See docs/POSTGRES-HARDENING.md.
ALTER SYSTEM SET password_encryption = 'scram-sha-256';

ALTER DATABASE owncast_bff SET statement_timeout = '30s';
ALTER DATABASE owncast_bff SET idle_in_transaction_session_timeout = '60s';
ALTER DATABASE owncast_bff SET lock_timeout = '10s';

REVOKE ALL ON SCHEMA   public   FROM PUBLIC;
REVOKE ALL ON DATABASE owncast_bff FROM PUBLIC;

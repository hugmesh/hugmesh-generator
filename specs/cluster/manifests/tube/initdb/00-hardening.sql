-- 00-hardening.sql — hugmesh-tube-db. Runs FIRST as the owner (POSTGRES_USER
-- "tube_bff") against the fresh "tube_bff" DB. General Postgres hardening; the
-- least-privilege app login role + grants are in 10-roles.sh.
-- See docs/POSTGRES-HARDENING.md.
ALTER SYSTEM SET password_encryption = 'scram-sha-256';

ALTER DATABASE tube_bff SET statement_timeout = '30s';
ALTER DATABASE tube_bff SET idle_in_transaction_session_timeout = '60s';
ALTER DATABASE tube_bff SET lock_timeout = '10s';

REVOKE ALL ON SCHEMA   public   FROM PUBLIC;
REVOKE ALL ON DATABASE tube_bff FROM PUBLIC;

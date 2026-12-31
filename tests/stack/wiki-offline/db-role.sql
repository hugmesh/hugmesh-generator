-- The offline wiki reader's database login on a Docker mesh (hugmesh-generator#1607): the
-- same role, the same read-only default and the same grants as the cluster's
-- specs/cluster/manifests/wiki-bff-api/wiki-snapshot-db-role-job.yaml. Everything below this
-- header must stay identical to that Job's SQL (tests/stack/test-wiki-offline-stack.sh checks).
-- init.sh runs it as the database owner (wikibff) with -v snap_pw=<a fresh password>.
DO $$
BEGIN
  IF to_regclass('public.wiki_page') IS NULL OR to_regclass('public.wiki_attachment') IS NULL THEN
    RAISE EXCEPTION 'wiki_page / wiki_attachment do not exist yet: wiki-bff has not run its Liquibase migration';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wikibff_snapshot') THEN
    CREATE ROLE wikibff_snapshot LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT CONNECTION LIMIT 2;
  END IF;
END
$$;
ALTER ROLE wikibff_snapshot WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT CONNECTION LIMIT 2 PASSWORD :'snap_pw';
ALTER ROLE wikibff_snapshot SET default_transaction_read_only = on;
GRANT CONNECT ON DATABASE wikibff TO wikibff_snapshot;
GRANT USAGE ON SCHEMA public TO wikibff_snapshot;
GRANT SELECT ON TABLE public.wiki_page, public.wiki_attachment TO wikibff_snapshot;
DO $$
BEGIN
  IF to_regclass('public.wiki_snapshot_state') IS NULL THEN
    RAISE NOTICE 'wiki_snapshot_state does not exist yet (older wiki-bff); the job runs on its nightly fallback';
    RETURN;
  END IF;
  GRANT SELECT ON TABLE public.wiki_snapshot_state TO wikibff_snapshot;
  GRANT INSERT (domain, last_attempt_at, last_outcome, last_duration_ms, last_built_at, last_file, last_pages, last_attachments, last_size_bytes, last_sha256, last_failure_at, last_failure_reason, current_file, snapshots_json, updated_at) ON TABLE public.wiki_snapshot_state TO wikibff_snapshot;
  GRANT UPDATE (last_attempt_at, last_outcome, last_duration_ms, last_built_at, last_file, last_pages, last_attachments, last_size_bytes, last_sha256, last_failure_at, last_failure_reason, current_file, snapshots_json, updated_at, rebuild_requested_at, rebuild_requested_by, rollback_requested_file, rollback_requested_at, rollback_requested_by) ON TABLE public.wiki_snapshot_state TO wikibff_snapshot;
END
$$;

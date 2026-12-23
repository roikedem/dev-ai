-- dev-ai pipeline schema (queue + cost accounting).
-- Reconstructed 20.7.2026: the tasks/cost_log tables were created ad hoc against
-- the DB and never checked in, so a DB move had no source of truth. This file is
-- that source of truth — apply it to any fresh queue database.
-- Web/NextAuth tables live separately in web/scripts/migrate.sql.

CREATE TABLE IF NOT EXISTS tasks (
  id              BIGSERIAL PRIMARY KEY,
  project_dir     TEXT NOT NULL,
  task_type       TEXT NOT NULL,
  task_key        TEXT,
  task_pr_number  TEXT,
  task_branch     TEXT,
  payload         JSONB NOT NULL,
  dedup_key       TEXT UNIQUE,
  status          TEXT NOT NULL DEFAULT 'queued',
  worker_host     TEXT,
  queued_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  started_at      TIMESTAMPTZ,
  completed_at    TIMESTAMPTZ,
  context_notes   TEXT,
  labels          TEXT[]
);

-- pop/peek: highest-priority queued task per project, oldest first on ties.
CREATE INDEX IF NOT EXISTS tasks_queue_idx
  ON tasks (project_dir, status, queued_at);

CREATE TABLE IF NOT EXISTS cost_log (
  id                  BIGSERIAL PRIMARY KEY,
  agent_type          TEXT NOT NULL,
  project_dir         TEXT,
  task_key            TEXT,
  task_type           TEXT,
  model               TEXT,
  input_tokens        BIGINT,
  output_tokens       BIGINT,
  cache_read_tokens   BIGINT,
  cache_write_tokens  BIGINT,
  cost_usd            NUMERIC(12,6),
  logged_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Row-level security: on for every public table, with no policies.
-- All clients (pipeline, dashboard) connect as the postgres role, which
-- bypasses it; the public Supabase API keys (anon/authenticated) see nothing.
-- Enabled on the live database 23.12.2026 after Supabase's advisor flagged
-- rls_disabled_in_public. The auth tables (users, accounts, sessions,
-- verification_token, web_users) are created by the dashboard, so guard them.
ALTER TABLE tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE cost_log ENABLE ROW LEVEL SECURITY;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['users','accounts','sessions','verification_token','web_users'] LOOP
    IF to_regclass('public.' || t) IS NOT NULL THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    END IF;
  END LOOP;
END $$;

-- 29_schema_migrations.sql
-- A record of which numbered migration files this database has had applied.
-- The runner (migrate.mjs) reads it to skip files that already ran. Safe to re-run.
BEGIN;

CREATE TABLE IF NOT EXISTS schema_migrations (
  filename   text PRIMARY KEY,
  checksum   text,                              -- sha256 of the file when it was applied
  applied_at timestamptz NOT NULL DEFAULT now(),
  applied_by text NOT NULL DEFAULT current_user,
  note       text,                              -- 'baseline' = recorded, not run, by --baseline-through
  CONSTRAINT schema_migrations_filename_fmt CHECK (filename ~ '^[0-9]+_[A-Za-z0-9_]+\.sql$')
);

-- Nobody but the database owner may read or write it.
ALTER TABLE schema_migrations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON schema_migrations FROM PUBLIC, gt_owner, gt_attendant, gt_app;

COMMIT;

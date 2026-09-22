-- ============================================================================
-- GentsThriftKe UAT: the marker that says "this database is a demo copy".
--
-- Written only by uat/build-db.mjs. The web service refuses to start with
-- APP_ENV=uat unless it can read this row (lib/environment.js), and
-- build-db.mjs refuses to wipe any database that has tables but no marker.
-- Production never has it, so it can never be mistaken for UAT, and UAT
-- tooling can never be pointed at it.
--
-- It lives in its own schema, gt_uat, because migrate.mjs --reset drops and
-- re-creates `public`: the marker must survive a rebuild (including a rebuild
-- that fails half way, which can then simply be run again).
--
-- Not a numbered migration on purpose: migrate.mjs never picks it up, so it
-- can never be applied to production by `node migrate.mjs`. Safe to re-run.
-- ============================================================================

BEGIN;

CREATE SCHEMA IF NOT EXISTS gt_uat;

CREATE TABLE IF NOT EXISTS gt_uat.environment (
  id        boolean PRIMARY KEY DEFAULT true CHECK (id),   -- exactly one row
  label     text NOT NULL,
  built_at  timestamptz NOT NULL DEFAULT now(),
  built_by  text NOT NULL DEFAULT current_user,
  note      text
);

INSERT INTO gt_uat.environment (id, label, note)
VALUES (true, 'UAT / Demo', 'Built by uat/build-db.mjs. Sample data only. Safe to wipe and rebuild.')
ON CONFLICT (id) DO UPDATE SET built_at = now(), built_by = current_user;

REVOKE ALL ON SCHEMA gt_uat FROM PUBLIC;
REVOKE ALL ON gt_uat.environment FROM PUBLIC;

-- The API checks the marker at start-up as gt_app, outside any staff session.
-- gt_app does not exist yet on the very first run (before migrations), so grant only if it does;
-- build-db.mjs runs this file again after the migrations.
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'gt_app') THEN
    GRANT USAGE ON SCHEMA gt_uat TO gt_app;
    GRANT SELECT ON gt_uat.environment TO gt_app;
  END IF;
END $$;

COMMIT;

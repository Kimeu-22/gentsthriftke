-- ============================================================================
-- The app's login role (gt_app) must have no rights of its own from gt_owner or
-- gt_attendant. It gets them only after SET LOCAL ROLE, one transaction at a time
-- (see asStaff() in server.js).
--
-- 05_multi_tenant.sql meant to do this with ALTER ROLE gt_app NOINHERIT. From
-- PostgreSQL 16 each membership keeps its own "inherit" setting, fixed when it is
-- granted, and 03_security.sql had already granted both. So on a database where
-- gt_app was new when 03_ ran, gt_app kept both roles' rights without switching.
--
-- This changes the setting on the two memberships. gt_app can still switch to either
-- role. No table, data or password changes. Safe to apply where the setting is
-- already right. Before applying, preflight/34_login_role_no_inherit.sql (read-only)
-- shows the current setting and whether this file can change it.
--
-- If it cannot put things right, it raises and changes nothing.
-- ============================================================================

BEGIN;

DO $$
DECLARE r record;
BEGIN
  -- Before PostgreSQL 16 the role's NOINHERIT flag decides, and 05_ already set it.
  IF current_setting('server_version_num')::int >= 160000 THEN
    -- On an existing membership this changes only the inherit setting.
    EXECUTE 'GRANT gt_owner, gt_attendant TO gt_app WITH INHERIT FALSE';
  END IF;

  -- The result must be right however it came about: no role's rights without switching...
  FOR r IN SELECT rolname FROM pg_roles
            WHERE rolname <> 'gt_app' AND pg_has_role('gt_app', oid, 'USAGE') LOOP
    RAISE EXCEPTION 'gt_app still holds the rights of role % without switching to it. It may have been granted by a different user: run preflight/34_login_role_no_inherit.sql. Nothing was changed.', r.rolname;
  END LOOP;

  -- ...and the app can still switch to both roles.
  IF NOT (pg_has_role('gt_app', 'gt_owner', 'MEMBER') AND pg_has_role('gt_app', 'gt_attendant', 'MEMBER')) THEN
    RAISE EXCEPTION 'gt_app is not a member of both gt_owner and gt_attendant, so the app could not work. Nothing was changed.';
  END IF;
END $$;

COMMIT;

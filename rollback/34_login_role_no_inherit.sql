-- Undoes 34_login_role_no_inherit.sql. It lives in rollback/ so migrate.mjs never picks it up.
--
-- WARNING: THIS PUTS THE SECURITY HOLE BACK. The app's login role will again be able to
-- read and change data without switching to a person's role.
--   * Use it only if the app stops working BECAUSE of file 34.
--   * Use it only where preflight/34_ showed "t" under inherit BEFORE file 34 was applied.
--     On a database that already showed "f", running this makes it less safe than it was.
--
-- It also removes the history row. Without that, migrate.mjs would think file 34 is still
-- applied and would never apply it again.
BEGIN;
DO $$
BEGIN
  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE 'GRANT gt_owner, gt_attendant TO gt_app WITH INHERIT TRUE';
  END IF;
END $$;
DELETE FROM public.schema_migrations WHERE filename = '34_login_role_no_inherit.sql';
COMMIT;

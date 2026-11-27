-- ============================================================================
-- Read-only check for 34_login_role_no_inherit.sql. Run it BEFORE applying that file,
-- with the same (owner) connection that will apply it. Run it again afterwards.
--   psql "$ADMIN_DATABASE_URL" -P pager=off -f preflight/34_login_role_no_inherit.sql
-- It only reads. It lives in preflight/ so migrate.mjs never picks it up.
-- A row marked STOP means: do not apply, find out why first.
-- ============================================================================
BEGIN READ ONLY;
WITH held AS (
  -- to_jsonb() keeps this readable on servers older than 16, which lack these two columns
  SELECT r.rolname AS role, g.rolname AS granted_by,
         to_jsonb(m) ->> 'inherit_option' AS inherit, to_jsonb(m) ->> 'set_option' AS can_switch
    FROM pg_auth_members m
    JOIN pg_roles r ON r.oid = m.roleid
    JOIN pg_roles a ON a.oid = m.member
    JOIN pg_roles g ON g.oid = m.grantor
   WHERE a.rolname = 'gt_app'
), open_to_login AS (
  SELECT count(*) AS n
    FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
     AND (has_table_privilege('gt_app', c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
          OR has_any_column_privilege('gt_app', c.oid, 'SELECT, INSERT, UPDATE'))
)
SELECT section, detail FROM (
  SELECT 1 AS n, 'server' AS section,
         'PostgreSQL ' || current_setting('server_version') || ', connected as ' || current_user AS detail
  UNION ALL
  SELECT 2, 'membership', role || ': inherit=' || coalesce(left(inherit, 1), 'n/a')
         || ', can switch=' || coalesce(left(can_switch, 1), 'n/a') || ', granted by ' || granted_by
    FROM held
  UNION ALL
  SELECT 3, 'tables and views open to the app login before it switches role', n::text FROM open_to_login
  UNION ALL
  SELECT 4, 'STOP', 'role ' || role || ' is inherited and was granted by ' || granted_by
         || ', not by you. File 34 would refuse and change nothing.'
    FROM held WHERE inherit = 'true' AND (granted_by <> current_user OR role NOT IN ('gt_owner', 'gt_attendant'))
  UNION ALL
  SELECT 4, 'STOP', 'gt_app is not a member of ' || want || '. Find out why first.'
    FROM unnest(ARRAY['gt_owner', 'gt_attendant']) AS want
   WHERE NOT EXISTS (SELECT 1 FROM held WHERE role = want)
  UNION ALL
  SELECT 5, 'result',
         CASE WHEN NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname <> 'gt_app' AND pg_has_role('gt_app', oid, 'USAGE'))
              THEN 'ALREADY CORRECT: the app login holds no other role''s rights without switching.'
              WHEN EXISTS (SELECT 1 FROM held WHERE inherit = 'true' AND (granted_by <> current_user OR role NOT IN ('gt_owner', 'gt_attendant')))
              THEN 'NOT CORRECT, and file 34 cannot fix it as you. See the STOP rows.'
              ELSE 'NOT CORRECT: the app login has rights without switching. File 34 can fix it.' END
) AS report
ORDER BY n, detail;
ROLLBACK;

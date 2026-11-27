-- ============================================================================
-- GentsThriftKe — what the app's login role can do on its own (34_login_role_no_inherit.sql)
-- psql only, rolled back at the end. Needs no seed data and changes no shop data.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_login_role.sql
-- Output lines starting FAIL are failures (CI greps for them).
--
-- Only PostgreSQL 16 or newer can show the fault that file 34 fixes, which is why CI
-- runs on the same major version as production.
-- ============================================================================

BEGIN;

-- Lets this test act as the app login for a moment. The ROLLBACK removes it.
DO $$ BEGIN
  IF NOT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
    EXECUTE 'GRANT gt_app TO CURRENT_USER';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.ok(label text, passed boolean)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN COALESCE(passed, false) THEN 'PASS  ' ELSE 'FAIL  ' END || label;
$$;
-- names that should not be there are printed on the FAIL line
CREATE OR REPLACE FUNCTION pg_temp.none(label text, offenders text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN offenders IS NULL THEN 'PASS  ' || label ELSE 'FAIL  ' || label || '  (' || offenders || ')' END;
$$;
CREATE OR REPLACE FUNCTION pg_temp.expect_err(label text, stmt text, want text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RAISE EXCEPTION 'ran' USING ERRCODE = 'ZZ999';            -- undo whatever it did
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want THEN 'PASS  ' || label
              WHEN SQLSTATE = 'ZZ999' THEN 'FAIL  ' || label || '  (it was allowed)'
              ELSE 'FAIL  ' || label || '  (got ' || SQLSTATE || ' ' || SQLERRM || ', wanted ' || want || ')' END;
END $$;
CREATE OR REPLACE FUNCTION pg_temp.runs(label text, stmt text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'PASS  ' || label;
EXCEPTION WHEN OTHERS THEN
  RETURN 'FAIL  ' || label || '  (' || SQLSTATE || ' ' || SQLERRM || ')';
END $$;
-- true only if the app login may switch to the role (a setting of its own from PostgreSQL 16)
CREATE OR REPLACE FUNCTION pg_temp.can_switch(p_role text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE ok boolean;
BEGIN
  EXECUTE format('SELECT pg_has_role(%L, %L, %L)', 'gt_app', p_role,
                 CASE WHEN current_setting('server_version_num')::int >= 160000 THEN 'SET' ELSE 'MEMBER' END) INTO ok;
  RETURN ok;
END $$;

-- ---------------------------------------------------------------- the memberships
SELECT pg_temp.none('the app login holds no other role''s rights without switching to it',
  (SELECT string_agg(rolname, ', ' ORDER BY rolname) FROM pg_roles
    WHERE rolname <> 'gt_app' AND pg_has_role('gt_app', oid, 'USAGE')));
SELECT pg_temp.ok('the app login can still switch to the owner role',     pg_temp.can_switch('gt_owner'));
SELECT pg_temp.ok('the app login can still switch to the attendant role', pg_temp.can_switch('gt_attendant'));

-- ---------------------------------------------------------------- everything in the app's schema
SELECT pg_temp.none('the app login has no right on any table or view, whole or by column',
  (SELECT string_agg(c.relname, ', ' ORDER BY c.relname) FROM pg_class c
    WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
      AND (has_table_privilege('gt_app', c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
           OR has_any_column_privilege('gt_app', c.oid, 'SELECT, INSERT, UPDATE'))));
SELECT pg_temp.none('the app login has no right on any sequence',
  (SELECT string_agg(s.relname, ', ' ORDER BY s.relname)
     FROM (SELECT oid, relname FROM pg_class
            WHERE relnamespace = 'public'::regnamespace AND relkind = 'S' OFFSET 0) s   -- OFFSET 0: filter first
    WHERE has_sequence_privilege('gt_app', s.oid, 'USAGE, SELECT, UPDATE')));
-- A function that runs with its owner's rights skips row-level security. Any new one the
-- app login can call must be a decision, not an accident: revoke it from PUBLIC, or add it here.
-- fn_debug_reset_pin is listed because it is there today; whether it should be is a separate question.
SELECT pg_temp.none('the app login can call no unexpected function that runs with owner rights',
  (SELECT string_agg(p.oid::regprocedure::text, ', ' ORDER BY p.proname) FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
      AND NOT EXISTS (SELECT 1 FROM pg_depend d
                       WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e')
      AND has_function_privilege('gt_app', p.oid, 'EXECUTE')
      AND p.proname NOT IN ('fn_authenticate_staff', 'fn_login_deactivated', 'fn_debug_reset_pin',
                            'sp_operator_report_list', 'sp_operator_report_decide',
                            'current_shop', 'current_staff_active')));

-- ---------------------------------------------------------------- the two person roles keep their rights
SELECT pg_temp.ok('the owner role can still read sale lines',
  has_table_privilege('gt_owner', 'public.sale_line', 'SELECT'));
SELECT pg_temp.ok('the attendant role can still read the stock list',
  has_table_privilege('gt_attendant', 'public.v_catalogue_public', 'SELECT'));

-- ---------------------------------------------------------------- acting as the app login
SET LOCAL ROLE gt_app;
SELECT pg_temp.expect_err('reading sale lines without switching role is refused',
  'SELECT unit_price, unit_cost FROM public.sale_line', '42501');
SELECT pg_temp.expect_err('reading stock movements without switching role is refused',
  'SELECT * FROM public.stock_movement', '42501');
SELECT pg_temp.expect_err('changing past sale lines without switching role is refused',
  'UPDATE public.sale_line SET unit_price = 0', '42501');
SELECT pg_temp.expect_err('adding a sale line without switching role is refused',
  'INSERT INTO public.sale_line (sale_id, product_id, qty, unit_price, unit_cost) VALUES (gen_random_uuid(), gen_random_uuid(), 1, 1, 1)', '42501');
SELECT pg_temp.expect_err('the report is refused without switching role',
  $q$SELECT public.fn_report('month', current_date)$q$, '42501');
-- what server.js really does before it switches role
SELECT pg_temp.runs('sign-in can still be checked',
  $q$SELECT * FROM public.fn_authenticate_staff('000000000', '0000')$q$);
SELECT pg_temp.runs('a switched-off sign-in can still be checked',
  $q$SELECT public.fn_login_deactivated('000000000', '0000')$q$);
RESET ROLE;
SELECT pg_temp.ok('the operator page functions can still be called',
      has_function_privilege('gt_app', 'public.sp_operator_report_list(text)', 'EXECUTE')
  AND has_function_privilege('gt_app', 'public.sp_operator_report_decide(text,uuid,boolean,text)', 'EXECUTE'));

ROLLBACK;

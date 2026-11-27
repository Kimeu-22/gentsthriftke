-- ============================================================================
-- GentsThriftKe — the migration history table (29_schema_migrations.sql)
-- psql only, rolled back at the end.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_migrations.sql
-- Output lines starting FAIL are failures (CI greps for them).
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.ok(label text, passed boolean)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN passed THEN 'PASS  ' ELSE 'FAIL  ' END || label;
$$;
CREATE OR REPLACE FUNCTION pg_temp.expect_err(label text, stmt text, want text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'FAIL  ' || label || '  (no error raised, wanted ' || want || ')';
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want THEN 'PASS  ' || label
              ELSE 'FAIL  ' || label || '  (got ' || SQLSTATE || ', wanted ' || want || ')' END;
END $$;

\echo '== migration history =='
SELECT pg_temp.ok('the history table exists', to_regclass('public.schema_migrations') IS NOT NULL);
SELECT pg_temp.ok('row-level security is on',
  (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.schema_migrations'::regclass));
SELECT pg_temp.ok('the app roles cannot read it',
  NOT has_table_privilege('gt_owner',     'public.schema_migrations', 'SELECT')
  AND NOT has_table_privilege('gt_attendant', 'public.schema_migrations', 'SELECT')
  AND NOT has_table_privilege('gt_app',       'public.schema_migrations', 'SELECT'));
SELECT pg_temp.ok('the app roles cannot change it',
  NOT has_table_privilege('gt_owner',     'public.schema_migrations', 'INSERT, UPDATE, DELETE')
  AND NOT has_table_privilege('gt_attendant', 'public.schema_migrations', 'INSERT, UPDATE, DELETE')
  AND NOT has_table_privilege('gt_app',       'public.schema_migrations', 'INSERT, UPDATE, DELETE'));
SELECT pg_temp.ok('files 01 to 03 and 05 to 29 are recorded',
  (SELECT count(DISTINCT split_part(filename, '_', 1)::int) FROM schema_migrations
    WHERE split_part(filename, '_', 1)::int BETWEEN 1 AND 29 AND split_part(filename, '_', 1)::int <> 4) = 28);

INSERT INTO schema_migrations (filename, note) VALUES ('9000_example.sql', 'test');
SELECT pg_temp.ok('a file can be recorded',
  (SELECT count(*) FROM schema_migrations WHERE filename = '9000_example.sql') = 1);
SELECT pg_temp.expect_err('the same file cannot be recorded twice',
  $q$INSERT INTO schema_migrations (filename) VALUES ('9000_example.sql')$q$, '23505');
SELECT pg_temp.expect_err('a name that is not a migration file is refused',
  $q$INSERT INTO schema_migrations (filename) VALUES ('not a migration.txt')$q$, '23514');

ROLLBACK;

-- ============================================================================
-- GentsThriftKe — day-close acceptance tests (psql only, rolled back at the end)
--
-- Self-contained: makes its own shops and staff, so it does not depend on the
-- older sections of 99_test.sql. Run against a THROWAWAY database only:
--   psql "$ADMIN_DATABASE_URL" -f 99_test_dayclose.sql
-- Sections are added release by release (2a settings, 2b cash out, ...).
-- ============================================================================

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got = want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 56) || 'got ' || COALESCE(got::text,'null')
      || '  want ' || COALESCE(want::text,'null');
$$;

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;

\set sz 'e0000001-0000-4000-8000-000000000001'
\set sw 'e0000002-0000-4000-8000-000000000002'
\set zo 'e1000001-0000-4000-8000-000000000001'
\set za 'e1000002-0000-4000-8000-000000000002'
\set wo 'e1000003-0000-4000-8000-000000000003'

INSERT INTO shop (id, name, default_float) VALUES
  (:'sz', 'Close Test Shop Z', 1000),
  (:'sw', 'Close Test Shop W',    0);
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id) VALUES
  (:'zo', 'Z Owner',     '254722000001', 'owner',     crypt('1234', gen_salt('bf')), :'sz'),
  (:'za', 'Z Attendant', '254722000002', 'attendant', crypt('5678', gen_salt('bf')), :'sz'),
  (:'wo', 'W Owner',     '254722000003', 'owner',     crypt('1234', gen_salt('bf')), :'sw');

\echo ''
\echo '=== 2a  shop settings ==============================================='

\echo '    --- defaults on a shop nobody configured ---'
SELECT t('default close time is 22:00',  (SELECT (close_time = time '22:00')::int FROM shop WHERE id = :'sw'), 1);
SELECT t('default open time is 09:00',   (SELECT (open_time  = time '09:00')::int FROM shop WHERE id = :'sw'), 1);
SELECT t('default trading days Mon-Sat', (SELECT cardinality(trading_days) FROM shop WHERE id = :'sw'), 6);
SELECT t('default timezone is Nairobi',  (SELECT (timezone = 'Africa/Nairobi')::int FROM shop WHERE id = :'sw'), 1);
SELECT t('no report email by default',   (SELECT (report_email IS NULL)::int FROM shop WHERE id = :'sw'), 1);

\echo '    --- shop Z owner saves settings through the function ---'
SELECT set_config('app.staff_id', :'zo', true);
SET LOCAL ROLE gt_owner;

SELECT t('setter returns the saved float',
         (sp_update_shop_settings('Owner@Example.com ', 1500, '09:30', '21:30', ARRAY[1,2,3,4,5,6])->>'default_float')::numeric, 1500);
SELECT t('email is trimmed and lower-cased',
         (SELECT (report_email = 'owner@example.com')::int FROM shop WHERE id = :'sz'), 1);
SELECT t('open time saved',   (SELECT (open_time  = time '09:30')::int FROM shop WHERE id = :'sz'), 1);
SELECT t('close time saved',  (SELECT (close_time = time '21:30')::int FROM shop WHERE id = :'sz'), 1);
SELECT t('days saved (Mon-Sat)', (SELECT cardinality(trading_days) FROM shop WHERE id = :'sz'), 6);
SELECT t('the day summary uses the new float',
         (fn_day_summary('2026-03-10')->'cash'->>'opening_float')::numeric, 1500);
SELECT t('a blank email clears it',
         (sp_update_shop_settings('  ', 1000, '09:00', '22:00', ARRAY[1,2,3,4,5,6])->>'report_email' IS NULL)::int, 1);
SELECT t('float went back to 1000',
         (fn_day_summary('2026-03-10')->'cash'->>'opening_float')::numeric, 1000);
SELECT t('days de-duplicated', jsonb_array_length(sp_update_shop_settings(NULL, 1000, '09:00', '22:00', ARRAY[6,1,1,7])->'trading_days'), 3);
SELECT sp_update_shop_settings(NULL, 1000, '09:00', '22:00', ARRAY[1,2,3,4,5,6]);

\echo '    --- bad input is refused with a plain message ---'
DO $$ BEGIN
  PERFORM sp_update_shop_settings('not-an-email', 1000, '09:00', '22:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  bad email accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  bad email refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings('a@b.co, c@d.co', 1000, '09:00', '22:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  two emails accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a list of emails refused (one address only)'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, -1, '09:00', '22:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  negative float accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  negative float refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '09:00', '22:00', ARRAY[]::integer[]);
  RAISE NOTICE 'FAIL  no trading days accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  empty trading days refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '09:00', '22:00', ARRAY[0,8]);
  RAISE NOTICE 'FAIL  day 0 / 8 accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  days outside 1-7 refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '22:00', '09:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  close before open accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  closing before opening refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '09:00', '23:45', ARRAY[1]);
  RAISE NOTICE 'FAIL  close after 23:30 accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  closing after 23:30 refused'; END $$;

\echo '    --- owners stay read-only on the shop table ---'
DO $$ BEGIN
  UPDATE shop SET default_float = 9 WHERE id = current_shop();
  RAISE NOTICE 'FAIL  owner updated shop directly';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  owner cannot UPDATE shop directly'; END $$;

\echo '    --- the settings audit row carries no email address ---'
RESET ROLE;
SELECT t('audit rows never mention an email address',
         (SELECT count(*) FROM audit_log WHERE table_name = 'shop' AND action = 'SETTINGS'
            AND (before::text ~ '@' OR after::text ~ '@'))::numeric, 0);
SELECT t('audit rows were written for the saves above',
         (SELECT (count(*) >= 4)::int FROM audit_log WHERE table_name = 'shop' AND action = 'SETTINGS' AND row_id = :'sz'), 1);

\echo '    --- shop W owner cannot touch shop Z ---'
SELECT set_config('app.staff_id', :'wo', true);
SET LOCAL ROLE gt_owner;
SELECT sp_update_shop_settings('w@shop.co', 250, '08:00', '20:00', ARRAY[1,2,3]);
RESET ROLE;
SELECT t('shop W saved its own float', (SELECT default_float FROM shop WHERE id = :'sw'), 250);
SELECT t('shop Z float untouched by W', (SELECT default_float FROM shop WHERE id = :'sz'), 1000);
SELECT t('shop Z email untouched by W', (SELECT (report_email IS NULL)::int FROM shop WHERE id = :'sz'), 1);
SELECT t('shop Z hours untouched by W', (SELECT (close_time = time '22:00')::int FROM shop WHERE id = :'sz'), 1);

\echo '    --- the attendant cannot read settings or change them ---'
SELECT set_config('app.staff_id', :'za', true);
SET LOCAL ROLE gt_attendant;
SELECT t('attendant can still read the shop name', (SELECT count(name) FROM shop), 1);
DO $$ BEGIN
  PERFORM default_float FROM shop;
  RAISE NOTICE 'FAIL  attendant read default_float';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot read default_float'; END $$;
DO $$ BEGIN
  PERFORM report_email FROM shop;
  RAISE NOTICE 'FAIL  attendant read report_email';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot read report_email'; END $$;
DO $$ BEGIN
  PERFORM * FROM shop;
  RAISE NOTICE 'FAIL  attendant SELECT * FROM shop worked';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot SELECT * FROM shop'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '09:00', '22:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  attendant changed settings';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot change settings'; END $$;
RESET ROLE;

ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);

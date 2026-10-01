-- ============================================================================
-- GentsThriftKe — recurring bills acceptance tests (psql only, rolled back at the end)
--
-- Self-contained: makes its own shops, staff and bills.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_recurring_bills.sql
--
-- Part 1 pins "today" (fn_generate_bills_for_shop takes the current month) to
-- test catch-up, idempotency, due-day clamping, every-N-months, stopped and
-- future templates, and a manual bill already in the slot.
-- Part 2 goes through the real functions as the real roles (owner, attendant,
-- another shop's owner) to test create / edit / stop and who may do what.
-- Output lines starting FAIL are failures (CI greps for them).
-- ============================================================================

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got = want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 58) || 'got ' || COALESCE(got::text,'null')
      || '  want ' || COALESCE(want::text,'null');
$$;

-- Runs one statement as the current role and checks the SQLSTATE it fails with.
CREATE OR REPLACE FUNCTION expect_err(label text, stmt text, want text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'FAIL  ' || rpad(label, 58) || 'no error raised, wanted ' || want;
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 58) || 'got ' || SQLSTATE || '  want ' || want;
END $$;

\set sa 'e0000001-0000-4000-8000-000000000001'
\set sb 'e0000002-0000-4000-8000-000000000002'
\set sc 'e0000003-0000-4000-8000-000000000003'
\set ao 'e1000001-0000-4000-8000-000000000001'
\set aa 'e1000002-0000-4000-8000-000000000002'
\set bo 'e1000003-0000-4000-8000-000000000003'

INSERT INTO shop (id, name) VALUES (:'sa', 'Recurring Test Shop A'), (:'sb', 'Recurring Test Shop B'),
                                   (:'sc', 'Recurring Test Shop C');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'A Owner',     '254744000001', 'owner',     crypt('1234', gen_salt('bf')), :'sa', true),
  (:'aa', 'A Attendant', '254744000002', 'attendant', crypt('5678', gen_salt('bf')), :'sa', true),
  (:'bo', 'B Owner',     '254744000003', 'owner',     crypt('1234', gen_salt('bf')), :'sb', true);

-- ============================================================================
\echo ''
\echo '=== part 1: generation with a pinned "today" ==='

INSERT INTO bill_template (shop_id, name, amount, amount_varies, due_day, every_n_months, start_period, end_period) VALUES
  (:'sa', 'Rent',      25000, false,  5, 1, '2026-01-01', NULL),
  (:'sa', 'Levy',        300, false, 31, 1, '2026-01-01', NULL),
  (:'sa', 'WiFi',       3000, true,  10, 1, '2026-03-01', NULL),
  (:'sa', 'INSURANCE',  4000, false, 20, 1, '2026-03-01', NULL),
  (:'sa', 'Soon',        100, false,  1, 1, '2026-09-01', NULL),
  (:'sa', 'Old',         100, false,  1, 1, '2026-01-01', '2026-02-01'),
  (:'sa', 'Licence',    9000, false, 15, 3, '2026-01-01', NULL),
  (:'sb', 'BRent',       500, false,  5, 1, '2026-01-01', NULL);
-- a one-off bill the owner already typed in for March, same name in a different case
INSERT INTO bill (shop_id, period, name, amount, due_date) VALUES (:'sa', '2026-03-01', 'Insurance', 999, '2026-03-20');

SELECT t('stage 1 (March): bills created for shop A', fn_generate_bills_for_shop(:'sa', '2026-03-01'), 10);
SELECT t('  Rent: Jan, Feb, Mar',                     (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Rent'), 3);
SELECT t('  Rent due on the 5th',                     (SELECT due_date - period FROM bill WHERE shop_id = :'sa' AND name = 'Rent' AND period = '2026-02-01'), 4);
SELECT t('  Rent amount copied from the template',    (SELECT amount FROM bill WHERE shop_id = :'sa' AND name = 'Rent' AND period = '2026-01-01'), 25000);
SELECT t('  a fixed bill is not flagged as an estimate', (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Rent' AND amount_estimated), 0);
SELECT t('  due day 31 in January is the 31st',      (SELECT due_date - DATE '2026-01-01' FROM bill WHERE shop_id = :'sa' AND name = 'Levy' AND period = '2026-01-01'), 30);
SELECT t('  due day 31 in February clamps to the 28th', (SELECT due_date - DATE '2026-02-01' FROM bill WHERE shop_id = :'sa' AND name = 'Levy' AND period = '2026-02-01'), 27);
SELECT t('  a varying bill is generated as an estimate', (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'WiFi' AND amount_estimated), 1);
SELECT t('  a stopped template stops at its end month', (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Old'), 2);
SELECT t('  a template starting later makes nothing yet', (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Soon'), 0);
SELECT t('  every 3 months: only January so far',    (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Licence'), 1);
SELECT t('  manual bill in the slot: no duplicate',   (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND lower(name) = 'insurance'), 1);
SELECT t('  manual bill is left exactly as typed',    (SELECT amount FROM bill WHERE shop_id = :'sa' AND lower(name) = 'insurance' AND period = '2026-03-01' AND template_id IS NULL), 999);
SELECT t('  shop B got nothing from shop A generation', (SELECT count(*) FROM bill WHERE shop_id = :'sb'), 0);

SELECT t('stage 2 (repeat, same month): nothing new',   fn_generate_bills_for_shop(:'sa', '2026-03-01'), 0);

-- paid bills must survive later generation untouched
UPDATE bill SET paid_at = now(), paid_by = :'ao'
 WHERE shop_id = :'sa' AND name = 'Rent' AND period = '2026-01-01';

SELECT t('stage 3 (August): missed months are caught up', fn_generate_bills_for_shop(:'sa', '2026-08-01'), 22);
SELECT t('  Rent now Jan..Aug',                        (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Rent'), 8);
SELECT t('  Rent January is still paid, amount unchanged', (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Rent' AND period = '2026-01-01' AND paid_at IS NOT NULL AND amount = 25000), 1);
SELECT t('  Levy in April is due on the 30th',         (SELECT due_date - DATE '2026-04-01' FROM bill WHERE shop_id = :'sa' AND name = 'Levy' AND period = '2026-04-01'), 29);
SELECT t('  every 3 months: Jan, Apr, Jul',            (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Licence'), 3);
SELECT t('  every 3 months: no bill in May',           (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Licence' AND period = '2026-05-01'), 0);
SELECT t('  the stopped template stays at 2 bills',    (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Old'), 2);
SELECT t('  a template starting in September still waits', (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Soon'), 0);
SELECT t('  the March manual bill is STILL not duplicated', (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND lower(name) = 'insurance' AND period = '2026-03-01'), 1);
SELECT t('  April onward comes from the template',     (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND lower(name) = 'insurance' AND template_id IS NOT NULL), 5);

SELECT t('stage 4 (September): the waiting template starts', fn_generate_bills_for_shop(:'sa', '2026-09-01'), 5);
SELECT t('  Soon: its first bill is September',        (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Soon' AND period = '2026-09-01'), 1);

SELECT t('shop B: its own template generates on its own call', fn_generate_bills_for_shop(:'sb', '2026-03-01'), 3);
SELECT t('  shop A bill count unchanged by shop B',    (SELECT count(*) FROM bill WHERE shop_id = :'sa' AND name = 'Rent'), 9);

-- leap year, in its own shop so counts above stay simple
INSERT INTO bill_template (shop_id, name, amount, due_day, start_period) VALUES (:'sc', 'Leap', 1, 29, '2028-02-01');
SELECT fn_generate_bills_for_shop(:'sc', '2028-02-01');
SELECT t('leap year: due day 29 in Feb 2028 is the 29th', (SELECT due_date - DATE '2028-02-01' FROM bill WHERE shop_id = :'sc' AND name = 'Leap'), 28);
SELECT t('  ...and 29 in Feb 2027 would clamp to the 28th', (fn_bill_due_date('2027-02-01', 29) - DATE '2027-02-01'), 27);
SELECT t('  ...while Feb 2028 keeps the 29th',           (fn_bill_due_date('2028-02-01', 29) - DATE '2028-02-01'), 28);

-- ============================================================================
\echo ''
\echo '=== part 2: the real functions, as the real roles ==='

-- the shop's own month, taken exactly as the functions take it
SELECT date_trunc('month', now() AT TIME ZONE 'Africa/Nairobi')::date AS cur \gset
SELECT (:'cur'::date - interval '1 month')::date AS prev \gset

SELECT set_config('app.staff_id', :'ao', true);
SET LOCAL ROLE gt_owner;

SELECT sp_create_bill_template('Live Wifi', 3000, true, 10, 1, NULL) AS tid \gset
SELECT t('owner creates a recurring bill: this month exists', (SELECT count(*) FROM bill WHERE template_id = :'tid' AND period = :'cur'), 1);
SELECT t('  it is flagged as an estimate',            (SELECT count(*) FROM bill WHERE template_id = :'tid' AND amount_estimated), 1);
SELECT t('  due on day 10 of this month',             (SELECT due_date - period FROM bill WHERE template_id = :'tid' AND period = :'cur'), 9);
SELECT t('  it starts in the shop''s current month',  (SELECT count(*) FROM bill_template WHERE id = :'tid' AND start_period = :'cur'), 1);
SELECT t('sp_generate_recurring_bills is repeatable', (SELECT count(*) FROM (SELECT sp_generate_recurring_bills() AS n) x WHERE n > 0) , 0);

SELECT expect_err('a live duplicate name is refused',   $q$SELECT sp_create_bill_template('live wifi', 1, false, 5)$q$, '23505');
SELECT expect_err('a blank name is refused',            $q$SELECT sp_create_bill_template('  ', 1, false, 5)$q$, '23514');
SELECT expect_err('a negative amount is refused',       $q$SELECT sp_create_bill_template('Neg', -1, false, 5)$q$, '23514');
SELECT expect_err('due day 32 is refused',              $q$SELECT sp_create_bill_template('D32', 1, false, 32)$q$, '23514');
SELECT expect_err('due day 0 is refused',               $q$SELECT sp_create_bill_template('D0', 1, false, 0)$q$, '23514');
SELECT expect_err('repeat every 0 months is refused',   $q$SELECT sp_create_bill_template('E0', 1, false, 5, 0)$q$, '23514');
SELECT expect_err('repeat every 13 months is refused',  $q$SELECT sp_create_bill_template('E13', 1, false, 5, 13)$q$, '23514');
SELECT expect_err('a start before this month is refused', format($q$SELECT sp_create_bill_template('Past', 1, false, 5, 1, %L)$q$, :'prev'), '23514');
SELECT expect_err('owner cannot insert a template directly', format($q$INSERT INTO bill_template (shop_id, name, due_day, start_period) VALUES (%L, 'Direct', 5, %L)$q$, :'sa', :'cur'), '42501');

-- a paid bill from an earlier month, made by this template, must not change on edit
RESET ROLE;
INSERT INTO bill (shop_id, period, name, amount, due_date, paid_at, paid_by, template_id)
VALUES (:'sa', :'prev', 'Live Wifi', 2800, :'prev'::date + 9, now(), :'ao', :'tid');
SELECT set_config('app.staff_id', :'ao', true);
SET LOCAL ROLE gt_owner;

SELECT sp_update_bill_template(:'tid', 'Live Wifi 2', 3500, false, 12);
SELECT t('edit: this month''s unpaid bill takes the new amount', (SELECT amount FROM bill WHERE template_id = :'tid' AND period = :'cur'), 3500);
SELECT t('  ...the new due day',                      (SELECT due_date - period FROM bill WHERE template_id = :'tid' AND period = :'cur'), 11);
SELECT t('  ...the new name',                         (SELECT count(*) FROM bill WHERE template_id = :'tid' AND period = :'cur' AND name = 'Live Wifi 2'), 1);
SELECT t('  ...and is no longer an estimate',         (SELECT count(*) FROM bill WHERE template_id = :'tid' AND period = :'cur' AND NOT amount_estimated), 1);
SELECT t('  the PAID bill from last month is untouched', (SELECT count(*) FROM bill WHERE template_id = :'tid' AND period = :'prev' AND name = 'Live Wifi' AND amount = 2800 AND paid_at IS NOT NULL), 1);
SELECT expect_err('editing someone else''s template says it does not exist', format($q$SELECT sp_update_bill_template(%L, 'x', 1, false, 5)$q$, gen_random_uuid()), 'P0001');

-- B's owner: sees none of A's templates and can change none of them
RESET ROLE;
SELECT set_config('app.staff_id', :'bo', true);
SET LOCAL ROLE gt_owner;
SELECT t('another shop''s owner sees none of A''s templates', (SELECT count(*) FROM bill_template WHERE shop_id = :'sa'), 0);
SELECT t('  ...and none of A''s bills',               (SELECT count(*) FROM bill WHERE shop_id = :'sa'), 0);
SELECT expect_err('B cannot edit A''s template',       format($q$SELECT sp_update_bill_template(%L, 'Hijack', 1, false, 5)$q$, :'tid'), 'P0001');
SELECT expect_err('B cannot stop A''s template',       format($q$SELECT sp_end_bill_template(%L)$q$, :'tid'), 'P0001');

-- the attendant may do none of it
RESET ROLE;
SELECT set_config('app.staff_id', :'aa', true);
SET LOCAL ROLE gt_attendant;
SELECT expect_err('attendant cannot create a recurring bill', $q$SELECT sp_create_bill_template('Att', 1, false, 5)$q$, '42501');
SELECT expect_err('attendant cannot generate bills',   $q$SELECT sp_generate_recurring_bills()$q$, '42501');
SELECT expect_err('attendant cannot edit a template',  format($q$SELECT sp_update_bill_template(%L, 'x', 1, false, 5)$q$, :'tid'), '42501');
SELECT expect_err('attendant cannot stop a template',  format($q$SELECT sp_end_bill_template(%L)$q$, :'tid'), '42501');
SELECT expect_err('attendant cannot read templates',   $q$SELECT count(*) FROM bill_template$q$, '42501');

-- stopping
RESET ROLE;
SELECT set_config('app.staff_id', :'ao', true);
SET LOCAL ROLE gt_owner;
SELECT sp_end_bill_template(:'tid');
SELECT t('stop: the template ends this month',         (SELECT count(*) FROM bill_template WHERE id = :'tid' AND end_period = :'cur'), 1);
SELECT t('  this month''s bill is still there',       (SELECT count(*) FROM bill WHERE template_id = :'tid' AND period = :'cur'), 1);
SELECT expect_err('stopping twice is refused',          format($q$SELECT sp_end_bill_template(%L)$q$, :'tid'), 'P0001');
SELECT expect_err('editing a stopped template is refused', format($q$SELECT sp_update_bill_template(%L, 'x', 1, false, 5)$q$, :'tid'), 'P0001');
RESET ROLE;
SELECT fn_generate_bills_for_shop(:'sa', (:'cur'::date + interval '3 months')::date);   -- three months later
SELECT t('  nothing more is generated after the end month: still 2 bills', (SELECT count(*) FROM bill WHERE template_id = :'tid'), 2);

-- a name can be reused once the old template has ended
SELECT set_config('app.staff_id', :'ao', true);
SET LOCAL ROLE gt_owner;
SELECT t('a stopped name can start again',             (SELECT count(*) FROM (SELECT sp_create_bill_template('Live Wifi 2', 10, false, 5)) x), 1);
RESET ROLE;

-- audit trail
SELECT t('creating a template is audited, with its shop', (SELECT count(*) FROM audit_log WHERE table_name = 'bill_template' AND action = 'INSERT' AND row_id = :'tid' AND shop_id = :'sa'), 1);

-- the shop's own calendar month, not UTC
INSERT INTO shop (id, name, timezone) VALUES ('e0000004-0000-4000-8000-000000000004', 'Far East Shop', 'Pacific/Kiritimati');
SELECT t('shop month follows the shop''s timezone',    (fn_shop_current_month('e0000004-0000-4000-8000-000000000004')
        = date_trunc('month', now() AT TIME ZONE 'Pacific/Kiritimati')::date)::int, 1);

\echo ''
\echo '=== done (rolled back) ==='
ROLLBACK;

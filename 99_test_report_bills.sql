-- ============================================================================
-- GentsThriftKe — "bills by name" in the owner report (28_report_bills_by_name.sql)
-- psql only, rolled back at the end. Self-contained: makes its own shops, staff and bills,
-- all in 2025 so the results do not depend on today's date.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_report_bills.sql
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
CREATE OR REPLACE FUNCTION tt(label text, got text, want text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got IS NOT DISTINCT FROM want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 58) || 'got ' || COALESCE(got,'null') || '  want ' || COALESCE(want,'null');
$$;
CREATE OR REPLACE FUNCTION expect_err(label text, stmt text, want text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'FAIL  ' || rpad(label, 58) || 'no error raised, wanted ' || want;
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 58) || 'got ' || SQLSTATE || '  want ' || want;
END $$;
-- sum of the itemised amounts, and the report's own bills total, for one report
CREATE OR REPLACE FUNCTION rows_sum(r jsonb) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
  SELECT COALESCE(SUM((x->>'amount')::numeric), 0) FROM jsonb_array_elements(r->'bills_by_name') x $$;
CREATE OR REPLACE FUNCTION row_of(r jsonb, nm text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  SELECT x FROM jsonb_array_elements(r->'bills_by_name') x WHERE x->>'name' = nm $$;
GRANT EXECUTE ON FUNCTION t(text,numeric,numeric), tt(text,text,text), expect_err(text,text,text),
                          rows_sum(jsonb), row_of(jsonb,text) TO gt_owner, gt_attendant;

\set sa 'f0000001-0000-4000-8000-000000000001'
\set sb 'f0000002-0000-4000-8000-000000000002'
\set ao 'f1000001-0000-4000-8000-000000000001'
\set aa 'f1000002-0000-4000-8000-000000000002'
\set bo 'f1000003-0000-4000-8000-000000000003'
\set tf 'f2000001-0000-4000-8000-000000000001'
\set tk 'f2000002-0000-4000-8000-000000000002'

INSERT INTO shop (id, name) VALUES (:'sa', 'Report Bills Shop A'), (:'sb', 'Report Bills Shop B');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'A Owner',     '254766000001', 'owner',     crypt('1234', gen_salt('bf')), :'sa', true),
  (:'aa', 'A Attendant', '254766000002', 'attendant', crypt('5678', gen_salt('bf')), :'sa', true),
  (:'bo', 'B Owner',     '254766000003', 'owner',     crypt('1234', gen_salt('bf')), :'sb', true);

-- "WiFi" was renamed to "Fibre" after March; KPLC varies; Rent is typed in by hand each month.
-- Both templates are already STOPPED (end_period set): the report must still itemise their
-- bills, and nothing here can generate more (generation runs only on dashboard/create/stop).
INSERT INTO bill_template (id, shop_id, name, amount, amount_varies, due_day, every_n_months, start_period, end_period, created_by) VALUES
  (:'tf', :'sa', 'Fibre', 3000, true, 10, 1, '2025-03-01', '2025-04-01', :'ao'),
  (:'tk', :'sa', 'KPLC',   900, true, 15, 1, '2025-06-01', '2025-06-01', :'ao');
INSERT INTO bill (shop_id, period, name, amount, due_date, paid_at, paid_by, template_id, amount_estimated) VALUES
  (:'sa', '2025-03-01', 'WiFi',   2800, '2025-03-10', '2025-03-09', :'ao', :'tf', false),
  (:'sa', '2025-04-01', 'Fibre',  3100, '2025-04-10', '2025-04-09', :'ao', :'tf', false),
  (:'sa', '2025-05-01', 'FIBRE ',  500, '2025-05-20', '2025-05-20', :'ao', NULL,  false),
  (:'sa', '2025-04-01', 'Rent',  25000, '2025-04-05', '2025-04-05', :'ao', NULL,  false),
  (:'sa', '2025-05-01', 'Rent',  25000, '2025-05-05', NULL,         NULL,  NULL,  false),
  (:'sa', '2025-06-01', 'KPLC',    900, '2025-06-15', NULL,         NULL,  :'tk', true),
  (:'sb', '2025-04-01', 'Rent',  99999, '2025-04-05', NULL,         NULL,  NULL,  false);

\echo ''
\echo '=== who may see it ==='
SET LOCAL ROLE gt_owner;
SELECT expect_err('owner cannot call fn_report_bills directly',
  format($$SELECT fn_report_bills(%L, '2025-01-01', '2025-12-31')$$, :'sb'), '42501');
RESET ROLE;
SELECT set_config('app.staff_id', :'aa', true);
SET LOCAL ROLE gt_attendant;
SELECT expect_err('attendant cannot run a report at all', $$SELECT fn_report('month', '2025-04-15')$$, '42501');
RESET ROLE;

\echo ''
\echo '=== month and day (free reports) ==='
SELECT set_config('app.staff_id', :'ao', true);
SET LOCAL ROLE gt_owner;
SELECT t('April: rows add up to the bills total',       rows_sum(fn_report('month', '2025-04-15')),
                                                         (fn_report('month', '2025-04-15')->'profit'->>'bills_accrued')::numeric);
SELECT t('April: 28,100 (rent + fibre)',                 rows_sum(fn_report('month', '2025-04-15')), 28100);
SELECT t('April: two rows',                              jsonb_array_length(fn_report('month', '2025-04-15')->'bills_by_name'), 2);
SELECT tt('April: largest first',                        fn_report('month', '2025-04-15')->'bills_by_name'->0->>'name', 'Rent');
SELECT t('April: shop B''s rent is not in shop A''s',    (SELECT count(*) FROM jsonb_array_elements(fn_report('month', '2025-04-15')->'bills_by_name') x
                                                           WHERE (x->>'amount')::numeric >= 99999), 0);
SELECT t('a day holding the period start adds up too',   rows_sum(fn_report('day', '2025-04-01')),
                                                         (fn_report('day', '2025-04-01')->'profit'->>'bills_accrued')::numeric);
SELECT t('a day with no bills: empty list',              jsonb_array_length(fn_report('day', '2025-04-02')->'bills_by_name'), 0);
SELECT t('a week adds up too',                           rows_sum(fn_report('week', '2025-04-01')),
                                                         (fn_report('week', '2025-04-01')->'profit'->>'bills_accrued')::numeric);

\echo ''
\echo '=== year: locked without a pass ==='
SELECT t('locked year report has no bill rows',          (fn_report('year', '2025-06-15') ? 'bills_by_name')::int, 0);
SELECT t('...and is still locked',                       (fn_report('year', '2025-06-15')->>'locked')::boolean::int, 1);
RESET ROLE;

-- the operator approves a day pass for today (admin connection)
INSERT INTO report_purchase (shop_id, amount, mpesa_code, status, requested_by, decided_at, decided_by, valid_on)
SELECT :'sa', 100, 'RBT1234567', 'approved', :'ao', now(), 'Test Operator', (now() AT TIME ZONE timezone)::date
  FROM shop WHERE id = :'sa';

\echo ''
\echo '=== year: open with a pass ==='
SET LOCAL ROLE gt_owner;
SELECT t('year: rows add up to the bills total',         rows_sum(fn_report('year', '2025-06-15')),
                                                         (fn_report('year', '2025-06-15')->'profit'->>'bills_accrued')::numeric);
SELECT t('year: 57,300 in all',                          rows_sum(fn_report('year', '2025-06-15')), 57300);
SELECT t('year: three rows (Rent, Fibre, KPLC)',         jsonb_array_length(fn_report('year', '2025-06-15')->'bills_by_name'), 3);
SELECT t('renamed WiFi + Fibre + one-off FIBRE: one row', (row_of(fn_report('year', '2025-06-15'), 'Fibre')->>'count')::int, 3);
SELECT t('...totalling 6,400',                           (row_of(fn_report('year', '2025-06-15'), 'Fibre')->>'amount')::numeric, 6400);
SELECT t('...under the template''s current name, no WiFi row', (row_of(fn_report('year', '2025-06-15'), 'WiFi') IS NULL)::int, 1);
SELECT t('...marked as repeating',                       (row_of(fn_report('year', '2025-06-15'), 'Fibre')->>'repeats')::boolean::int, 1);
SELECT t('...all paid',                                  (row_of(fn_report('year', '2025-06-15'), 'Fibre')->>'unpaid')::numeric, 0);
SELECT t('Rent: two bills, 25,000 still unpaid',         (row_of(fn_report('year', '2025-06-15'), 'Rent')->>'unpaid')::numeric, 25000);
SELECT t('Rent typed by hand is not marked repeating',   (row_of(fn_report('year', '2025-06-15'), 'Rent')->>'repeats')::boolean::int, 0);
SELECT t('KPLC unpaid amount is flagged an estimate',    (row_of(fn_report('year', '2025-06-15'), 'KPLC')->>'unpaid_estimated')::boolean::int, 1);
SELECT t('a fully paid row is never an estimate',        (row_of(fn_report('year', '2025-06-15'), 'Fibre')->>'unpaid_estimated')::boolean::int, 0);
SELECT tt('order: Rent, Fibre, KPLC',                    (SELECT string_agg(x->>'name', ',' ORDER BY n) FROM jsonb_array_elements(fn_report('year', '2025-06-15')->'bills_by_name') WITH ORDINALITY a(x, n)),
                                                         'Rent,Fibre,KPLC');
SELECT t('stopped templates are hidden from the owner list', (SELECT count(*) FROM bill_template WHERE shop_id = :'sa' AND end_period IS NULL), 0);
SELECT t('...but their bills are all itemised (Fibre + KPLC)', (row_of(fn_report('year', '2025-06-15'), 'Fibre')->>'count')::int
                                                          + (row_of(fn_report('year', '2025-06-15'), 'KPLC')->>'count')::int, 4);
RESET ROLE;

\echo ''
\echo '=== shop B sees only its own ==='
SELECT set_config('app.staff_id', :'bo', true);
SET LOCAL ROLE gt_owner;
SELECT t('shop B April: one row, its own 99,999',        rows_sum(fn_report('month', '2025-04-15')), 99999);
RESET ROLE;

\echo ''
\echo '=== done (rolled back) ==='
ROLLBACK;

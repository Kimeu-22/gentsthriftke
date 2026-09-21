-- ============================================================================
-- GentsThriftKe -- paid-report (quarter / half-year / year) acceptance tests
-- (psql only, rolled back at the end)
--
-- Self-contained: makes its own shops, staff, stock and sales in 2025. Run against a
-- THROWAWAY database only:   psql "$ADMIN_DATABASE_URL" -f 99_test_paywall.sql
--
-- Shop P pays for reports. Shop Q is a canary: P's payment must never unlock Q.
-- Sales sit on the awkward edges: 23:30 on 31 March, 00:30 on 1 April (still 31 March
-- in UTC), 23:00 on 30 June and 08:00 on 1 July.
-- ============================================================================

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got IS NOT DISTINCT FROM want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 62) || 'got ' || COALESCE(got::text,'null') || '  want ' || COALESCE(want::text,'null');
$$;
CREATE OR REPLACE FUNCTION tt(label text, got text, want text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got IS NOT DISTINCT FROM want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 62) || 'got ' || COALESCE(got,'null') || '  want ' || COALESCE(want,'null');
$$;

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;

\set sp 'e0000001-0000-4000-8000-000000000001'
\set sq 'e0000002-0000-4000-8000-000000000002'
\set po 'e1000001-0000-4000-8000-000000000001'
\set pa 'e1000002-0000-4000-8000-000000000002'
\set qo 'e1000003-0000-4000-8000-000000000003'

INSERT INTO shop (id, name) VALUES (:'sp', 'Paywall Test Shop P'), (:'sq', 'Paywall Test Shop Q');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'po', 'P Owner',     '254744000001', 'owner',     crypt('1234', gen_salt('bf')), :'sp', true),
  (:'pa', 'P Attendant', '254744000002', 'attendant', crypt('5678', gen_salt('bf')), :'sp', true),
  (:'qo', 'Q Owner',     '254744000003', 'owner',     crypt('1234', gen_salt('bf')), :'sq', true);
INSERT INTO product (name, category, sell_price, active, shop_id) VALUES
  ('PTee', 'Casual', 500, true, :'sp'), ('QTee', 'Casual', 300, true, :'sq');

INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note) VALUES
  (gen_random_uuid(), :'po', :'sp', '2025-01-15 10:00+03', 'pw-S1'),
  (gen_random_uuid(), :'po', :'sp', '2025-03-31 23:30+03', 'pw-S2'),
  (gen_random_uuid(), :'po', :'sp', '2025-04-01 00:30+03', 'pw-S3'),
  (gen_random_uuid(), :'po', :'sp', '2025-06-30 23:00+03', 'pw-S4'),
  (gen_random_uuid(), :'po', :'sp', '2025-07-01 08:00+03', 'pw-S5'),
  (gen_random_uuid(), :'po', :'sp', '2025-10-05 10:00+03', 'pw-S6'),
  (gen_random_uuid(), :'po', :'sp', '2024-12-20 10:00+03', 'pw-S7'),
  (gen_random_uuid(), :'qo', :'sq', '2025-02-10 10:00+03', 'pw-Q1');
INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
SELECT s.id, p.id, v.q, v.pr, 100
  FROM (VALUES ('pw-S1',2,500), ('pw-S2',1,500), ('pw-S3',1,500), ('pw-S4',1,900), ('pw-S5',1,500),
               ('pw-S6',2,500), ('pw-S7',1,500)) v(note,q,pr)
  JOIN sale s ON s.note = v.note AND s.shop_id = :'sp' JOIN product p ON p.name = 'PTee' AND p.shop_id = :'sp';
INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
SELECT s.id, p.id, 1, 300, 100 FROM sale s JOIN product p ON p.name = 'QTee' AND p.shop_id = :'sq' WHERE s.note = 'pw-Q1';
INSERT INTO payment (sale_id, client_uuid, method, amount, received_at, staff_id, shop_id)
SELECT s.id, gen_random_uuid(), 'cash', (SELECT SUM(qty*unit_price) FROM sale_line WHERE sale_id = s.id), s.occurred_at, s.staff_id, s.shop_id
  FROM sale s WHERE s.note LIKE 'pw-%';

-- readers, run under whichever role and session is active
CREATE FUNCTION rp(g text, d date, path text) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT (fn_report(g, d) #>> string_to_array(path, ','))::numeric $$;
CREATE FUNCTION rt(g text, d date, path text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT fn_report(g, d) #>> string_to_array(path, ',') $$;
-- runs a statement that must fail with the given SQLSTATE
CREATE FUNCTION must_fail(label text, stmt text, want_state text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'FAIL  ' || label || '  (no error)';
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want_state THEN 'PASS  ' ELSE 'FAIL  ' END || rpad(label, 62) || SQLSTATE || ': ' || SQLERRM;
END $$;

\echo ''
\echo '=== free periods stay free ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('a month report is not locked',            rt('month','2025-03-15','locked'), NULL);
SELECT t ('the March report has figures',            rp('month','2025-03-15','sales,total'), 500);
SELECT tt('a week report is not locked',             rt('week','2025-03-14','locked'), NULL);
SELECT tt('a day report is not locked',              rt('day','2025-01-15','locked'), NULL);

\echo ''
\echo '=== an unpaid quarter, half-year and year come back locked, with no money in them ==='
SELECT tt('quarter is locked',                       rt('quarter','2025-02-10','locked'), 'true');
SELECT tt('half-year is locked',                     rt('half','2025-02-10','locked'), 'true');
SELECT tt('year is locked',                          rt('year','2025-02-10','locked'), 'true');
SELECT t ('Q1 teaser: number of sales',              rp('quarter','2025-02-10','sales_count'), 2);
SELECT t ('Q2 teaser: 00:30 on 1 April belongs to Q2', rp('quarter','2025-05-10','sales_count'), 2);
SELECT t ('Q3 teaser',                               rp('quarter','2025-08-10','sales_count'), 1);
SELECT t ('H1 teaser',                               rp('half','2025-02-10','sales_count'), 4);
SELECT t ('H2 teaser',                               rp('half','2025-09-10','sales_count'), 2);
SELECT t ('year teaser',                             rp('year','2025-02-10','sales_count'), 6);
SELECT t ('price is KES 100',                        rp('quarter','2025-02-10','price'), 100);
SELECT tt('Q1 covers 1 Jan..31 Mar',                 rt('quarter','2025-02-10','period,from') || '..' || rt('quarter','2025-02-10','period,to'), '2025-01-01..2025-03-31');
SELECT tt('H2 covers 1 Jul..31 Dec',                 rt('half','2025-09-10','period,from') || '..' || rt('half','2025-09-10','period,to'), '2025-07-01..2025-12-31');
SELECT t ('locked answer has no sales/money/profit/debt/stock keys',
          (SELECT count(*) FROM jsonb_object_keys(fn_report('quarter','2025-02-10')) k
            WHERE k IN ('sales','money_in','profit','debt','stock','daily','top_items','attendants','previous','change')), 0);
SELECT t ('locked answer carries no customer phone or logo data',
          (fn_report('quarter','2025-02-10')::text ~ 'customer_phone|data_uri')::int, 0);
SELECT tt('no purchase yet',                         rt('quarter','2025-02-10','purchase'), NULL);
SELECT t ('the other shop is not visible: sales_count is this shop only', rp('year','2025-02-10','sales_count'), 6);

\echo ''
\echo '=== asking for an unlock: who, what, and which mistakes are refused ==='
SELECT must_fail('a month cannot be bought',       $$SELECT sp_request_report('month', NULL, 'ABC1234567')$$, '23514');
SELECT must_fail('a day cannot be bought',         $$SELECT sp_request_report('day', NULL, 'ABC1234567')$$, '23514');
SELECT must_fail('a missing type is refused',      $$SELECT sp_request_report(NULL, NULL, 'ABC1234567')$$, '23514');
SELECT must_fail('a short code is refused',        $$SELECT sp_request_report('quarter', '2025-02-10', 'ABC123')$$, '23514');
SELECT must_fail('a code with symbols is refused', $$SELECT sp_request_report('quarter', '2025-02-10', 'ABC123456!')$$, '23514');
SELECT must_fail('a missing code is refused',      $$SELECT sp_request_report('quarter', '2025-02-10', NULL)$$, '23514');
SELECT must_fail('a future period is refused',     $$SELECT sp_request_report('year', '2100-01-01', 'ABC1234567')$$, '23514');
RESET ROLE;
SELECT set_config('app.staff_id', :'pa', true);
SET LOCAL ROLE gt_attendant;
SELECT must_fail('attendant cannot call fn_report', $$SELECT fn_report('quarter', '2025-02-10')$$, '42501');
SELECT must_fail('attendant cannot ask for an unlock', $$SELECT sp_request_report('quarter', '2025-02-10', 'ABC1234567')$$, '42501');
RESET ROLE;

\echo ''
\echo '=== a pending payment does not unlock; lower case codes are tidied up ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('request Q1 (code typed in lower case)',   (sp_request_report('quarter', '2025-02-10', ' abc1234567 '))->>'status', 'pending');
SELECT tt('Q1 still locked while pending',           rt('quarter','2025-02-10','locked'), 'true');
SELECT tt('...and says the payment is pending',      rt('quarter','2025-02-10','purchase,status'), 'pending');
SELECT tt('...with the normalised code',             rt('quarter','2025-02-10','purchase,mpesa_code'), 'ABC1234567');
SELECT must_fail('the same period cannot be requested twice', $$SELECT sp_request_report('quarter', '2025-03-01', 'XYZ1234567')$$, 'P0001');
SELECT must_fail('a used code cannot be reused for another period', $$SELECT sp_request_report('quarter', '2025-05-10', 'ABC1234567')$$, 'P0001');
SELECT must_fail('a used code differing only in case is caught', $$SELECT sp_request_report('quarter', '2025-05-10', 'abc1234567')$$, 'P0001');
RESET ROLE;
SELECT set_config('app.staff_id', :'qo', true);
SET LOCAL ROLE gt_owner;
SELECT must_fail('another shop cannot use the same code', $$SELECT sp_request_report('quarter', '2025-02-10', 'ABC1234567')$$, 'P0001');
SELECT tt('the other shop sees no purchase for its own Q1', rt('quarter','2025-02-10','purchase'), NULL);
SELECT t ('the other shop sees its own teaser (1 sale)',  rp('quarter','2025-02-10','sales_count'), 1);
RESET ROLE;

\echo ''
\echo '=== the operator approves (admin connection only) ==='
SELECT id AS q1id FROM report_purchase WHERE shop_id = :'sp' AND granularity = 'quarter' AND period_start = '2025-01-01' \gset
SELECT tt('approve Q1',                              (sp_decide_report_purchase(:'q1id'::uuid, true, NULL, 'Test Operator'))->>'status', 'approved');
SELECT must_fail('approving twice is refused',       format($$SELECT sp_decide_report_purchase(%L::uuid, true, NULL, 'x')$$, :'q1id'), 'P0001');
SELECT must_fail('rejecting an approved one is refused', format($$SELECT sp_decide_report_purchase(%L::uuid, false, 'no', 'x')$$, :'q1id'), 'P0001');
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('Q1 is now open',                          rt('quarter','2025-02-10','locked'), NULL);
SELECT tt('Q1 opens from any date inside it',        rt('quarter','2025-03-31','locked'), NULL);
SELECT t ('Q1 sales total 1000 + 500',               rp('quarter','2025-02-10','sales,total'), 1500);
SELECT t ('Q1 sales count',                          rp('quarter','2025-02-10','sales,count'), 2);
SELECT t ('Q1 gross profit 1500 - 300',              rp('quarter','2025-02-10','profit,gross'), 1200);
SELECT t ('Q1 money in',                             rp('quarter','2025-02-10','money_in,total'), 1500);
SELECT tt('Q1 period from',                          rt('quarter','2025-02-10','period,from'), '2025-01-01');
SELECT tt('Q1 period to',                            rt('quarter','2025-02-10','period,to'), '2025-03-31');
SELECT tt('Q1 is a full period',                     rt('quarter','2025-02-10','partial'), 'false');
SELECT t ('previous quarter (Q4 2024) sales',        rp('quarter','2025-02-10','previous,sales_total'), 500);
SELECT t ('change vs previous quarter: +200%',       rp('quarter','2025-02-10','change,sales_total'), 200);
SELECT t ('Q1 = January + February + March (free months)',
          rp('month','2025-01-10','sales,total') + rp('month','2025-02-10','sales,total') + rp('month','2025-03-10','sales,total'),
          rp('quarter','2025-02-10','sales,total'));
SELECT t ('Q1 gross = sum of its three months',
          rp('month','2025-01-10','profit,gross') + rp('month','2025-02-10','profit,gross') + rp('month','2025-03-10','profit,gross'),
          rp('quarter','2025-02-10','profit,gross'));
SELECT tt('paying for Q1 does not open Q2',          rt('quarter','2025-05-10','locked'), 'true');
SELECT tt('...or the first half',                    rt('half','2025-02-10','locked'), 'true');
SELECT tt('...or the year',                          rt('year','2025-02-10','locked'), 'true');
SELECT tt('...or Q1 of another year',                rt('quarter','2024-02-10','locked'), 'true');
SELECT must_fail('an unlocked report cannot be bought again', $$SELECT sp_request_report('quarter', '2025-02-10', 'NEW1234567')$$, 'P0001');
RESET ROLE;
SELECT set_config('app.staff_id', :'qo', true);
SET LOCAL ROLE gt_owner;
SELECT tt('the OTHER shop is still locked on Q1',    rt('quarter','2025-02-10','locked'), 'true');
RESET ROLE;

\echo ''
\echo '=== half-year and year: totals, boundaries, comparisons ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('request H1',                              (sp_request_report('half', '2025-06-30', 'HAL1234567'))->>'status', 'pending');
SELECT tt('request the year',                        (sp_request_report('year', '2025-12-31', 'YER1234567'))->>'status', 'pending');
SELECT tt('request Q2',                              (sp_request_report('quarter', '2025-04-01', 'QTR2234567'))->>'status', 'pending');
RESET ROLE;
SELECT sp_decide_report_purchase(id, true, NULL, 'Test Operator') FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending';
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT t ('Q2 total = 1 April 00:30 + 30 June 23:00', rp('quarter','2025-05-10','sales,total'), 1400);
SELECT t ('Q2 count',                                rp('quarter','2025-05-10','sales,count'), 2);
SELECT t ('H1 total',                                rp('half','2025-06-30','sales,total'), 2900);
SELECT tt('H1 period',                               rt('half','2025-06-30','period,from') || '..' || rt('half','2025-06-30','period,to'), '2025-01-01..2025-06-30');
SELECT t ('H1 = Q1 + Q2',                            rp('half','2025-02-01','sales,total'), rp('quarter','2025-02-10','sales,total') + rp('quarter','2025-05-10','sales,total'));
SELECT t ('H1 change vs H2 2024: +480%',             rp('half','2025-06-30','change,sales_total'), 480);
SELECT tt('H2 (not paid) is still locked',           rt('half','2025-07-01','locked'), 'true');
SELECT t ('year total (6 sales)',                    rp('year','2025-12-31','sales,total'), 4400);
SELECT t ('year count',                              rp('year','2025-06-01','sales,count'), 6);
SELECT tt('year period',                             rt('year','2025-06-01','period,from') || '..' || rt('year','2025-06-01','period,to'), '2025-01-01..2025-12-31');
SELECT t ('year = sum of its twelve months',
          (SELECT sum(rp('month', make_date(2025, m, 10), 'sales,total')) FROM generate_series(1,12) m), rp('year','2025-06-01','sales,total'));
SELECT t ('year gross profit = sum of its twelve months',
          (SELECT sum(rp('month', make_date(2025, m, 10), 'profit,gross')) FROM generate_series(1,12) m), rp('year','2025-06-01','profit,gross'));
SELECT t ('year change vs 2024: +780%',              rp('year','2025-06-01','change,sales_total'), 780);
SELECT t ('year daily series covers 365 days or fewer entries', (jsonb_array_length(fn_report('year','2025-06-01')->'daily') BETWEEN 1 AND 365)::int, 1);
SELECT t ('year: daily totals add up to the sales total',
          (SELECT sum((d->>'total')::numeric) FROM jsonb_array_elements(fn_report('year','2025-06-01')->'daily') d), rp('year','2025-06-01','sales,total'));
SELECT tt('the report still names the shop',         rt('year','2025-06-01','shop,name'), 'Paywall Test Shop P');
RESET ROLE;

\echo ''
\echo '=== reject with a reason, then try again with the same code ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('request Q3',                              (sp_request_report('quarter', '2025-08-01', 'REJ1234567'))->>'status', 'pending');
RESET ROLE;
SELECT id AS q3id FROM report_purchase WHERE shop_id = :'sp' AND granularity = 'quarter' AND period_start = '2025-07-01' \gset
SELECT must_fail('rejecting without a reason is refused', format($$SELECT sp_decide_report_purchase(%L::uuid, false, '  ', 'op')$$, :'q3id'), 'P0001');
SELECT tt('reject Q3',                               (sp_decide_report_purchase(:'q3id'::uuid, false, 'Amount received was KES 50', 'Test Operator'))->>'status', 'rejected');
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('Q3 is still locked',                      rt('quarter','2025-08-01','locked'), 'true');
SELECT tt('...and shows it was rejected',            rt('quarter','2025-08-01','purchase,status'), 'rejected');
SELECT tt('...with the operator''s reason',          rt('quarter','2025-08-01','purchase,note'), 'Amount received was KES 50');
SELECT tt('the owner may ask again, even with the same code', (sp_request_report('quarter', '2025-08-01', 'REJ1234567'))->>'status', 'pending');
SELECT tt('the newest request is the one shown',     rt('quarter','2025-08-01','purchase,status'), 'pending');
RESET ROLE;
SELECT sp_decide_report_purchase(id, true, NULL, 'Test Operator') FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending';
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT t ('Q3 opens once approved (500)',            rp('quarter','2025-08-01','sales,total'), 500);
RESET ROLE;

\echo ''
\echo '=== the running year: partial figures, same number of days as last year ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT (sp_request_report('year', NULL, 'NOW1234567'))->>'status' AS ignore \gset
RESET ROLE;
SELECT sp_decide_report_purchase(id, true, NULL, 'Test Operator') FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending';
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('current year is open',                    rt('year',NULL,'locked'), NULL);
SELECT tt('current year is partial',                 rt('year',NULL,'partial'), 'true');
SELECT t ('elapsed days = day of the year in Nairobi',
          rp('year',NULL,'elapsed_days'), extract(doy FROM (now() AT TIME ZONE (SELECT timezone FROM shop WHERE id = current_shop())))::numeric);
RESET ROLE;

\echo ''
\echo '=== the pending cap ==='
INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by)
SELECT :'sp', 'quarter', make_date(2010 + i, 1, 1), 100, 'CAP' || lpad(i::text, 7, '0'), :'po' FROM generate_series(1, 10) i;
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT must_fail('an eleventh waiting payment is refused', $$SELECT sp_request_report('half', '2025-02-10', 'CAP9999999')$$, 'P0001');
RESET ROLE;
DELETE FROM report_purchase WHERE mpesa_code LIKE 'CAP%';

\echo ''
\echo '=== nobody but the operator can touch the payments ==='
SELECT t ('owner cannot execute the decision function', has_function_privilege('gt_owner', 'sp_decide_report_purchase(uuid,boolean,text,text)', 'EXECUTE')::int, 0);
SELECT t ('attendant cannot execute the decision function', has_function_privilege('gt_attendant', 'sp_decide_report_purchase(uuid,boolean,text,text)', 'EXECUTE')::int, 0);
SELECT t ('the app login cannot execute the decision function', has_function_privilege('gt_app', 'sp_decide_report_purchase(uuid,boolean,text,text)', 'EXECUTE')::int, 0);
SELECT t ('nobody can call the report core directly', has_function_privilege('gt_owner', 'fn_report_core(uuid,date,date,date,date)', 'EXECUTE')::int, 0);
SELECT t ('owner has no table privileges on payments', (has_table_privilege('gt_owner','report_purchase','SELECT') OR has_table_privilege('gt_owner','report_purchase','INSERT') OR has_table_privilege('gt_owner','report_purchase','UPDATE') OR has_table_privilege('gt_owner','report_purchase','DELETE'))::int, 0);
SELECT t ('attendant has no table privileges on payments', (has_table_privilege('gt_attendant','report_purchase','SELECT') OR has_table_privilege('gt_attendant','report_purchase','INSERT') OR has_table_privilege('gt_attendant','report_purchase','UPDATE'))::int, 0);
SELECT t ('attendant cannot execute the request function', has_function_privilege('gt_attendant', 'sp_request_report(text,date,text)', 'EXECUTE')::int, 0);
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT must_fail('owner cannot approve their own payment', $$UPDATE report_purchase SET status = 'approved' WHERE status = 'pending'$$, '42501');
SELECT must_fail('owner cannot insert an approved payment', format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, status, decided_at, requested_by) VALUES (%L, 'year', '2019-01-01', 0, 'FRE1234567', 'approved', now(), %L)$$, :'sp', :'po'), '42501');
SELECT must_fail('owner cannot read the payments table', $$SELECT * FROM report_purchase$$, '42501');
SELECT must_fail('owner cannot call the decision function', format($$SELECT sp_decide_report_purchase(%L::uuid, true, NULL, 'x')$$, :'q1id'), '42501');
RESET ROLE;

\echo ''
\echo '=== table rules ==='
SELECT must_fail('a quarter must start on a quarter start', format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by) VALUES (%L, 'quarter', '2019-02-01', 100, 'BAD1234567', %L)$$, :'sp', :'po'), '23514');
SELECT must_fail('a half must start 1 Jan or 1 Jul',        format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by) VALUES (%L, 'half', '2019-04-01', 100, 'BAD2234567', %L)$$, :'sp', :'po'), '23514');
SELECT must_fail('a year must start 1 Jan',                 format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by) VALUES (%L, 'year', '2019-07-01', 100, 'BAD3234567', %L)$$, :'sp', :'po'), '23514');
SELECT must_fail('a month is not a purchasable type',       format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by) VALUES (%L, 'month', '2019-07-01', 100, 'BAD4234567', %L)$$, :'sp', :'po'), '23514');
SELECT must_fail('a code must be 10 capital letters/digits', format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by) VALUES (%L, 'year', '2019-01-01', 100, 'bad', %L)$$, :'sp', :'po'), '23514');
SELECT must_fail('two live purchases for one period cannot exist', format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by) VALUES (%L, 'quarter', '2025-01-01', 100, 'DUP1234567', %L)$$, :'sp', :'po'), '23505');
SELECT must_fail('two live uses of one code cannot exist', format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by) VALUES (%L, 'quarter', '2018-01-01', 100, 'ABC1234567', %L)$$, :'sp', :'po'), '23505');
SELECT must_fail('a pending row must not carry a decision time', format($$INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by, decided_at) VALUES (%L, 'quarter', '2017-01-01', 100, 'DEC1234567', %L, now())$$, :'sp', :'po'), '23514');

\echo ''
\echo '=== everything is written to the audit log ==='
SELECT t ('requests are audited',   (SELECT count(*) FROM audit_log WHERE table_name = 'report_purchase' AND action = 'REPORT_REQUESTED' AND actor = :'po')::int, 7);
SELECT t ('approvals are audited (with no owner as actor)', (SELECT count(*) FROM audit_log WHERE table_name = 'report_purchase' AND action = 'REPORT_APPROVED' AND actor IS NULL AND after->>'operator' = 'Test Operator')::int, 6);
SELECT t ('the rejection is audited with its note', (SELECT count(*) FROM audit_log WHERE table_name = 'report_purchase' AND action = 'REPORT_REJECTED' AND after->>'note' = 'Amount received was KES 50')::int, 1);

DROP FUNCTION rp(text, date, text);
DROP FUNCTION rt(text, date, text);
DROP FUNCTION must_fail(text, text, text);

ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);
DROP FUNCTION IF EXISTS tt(text, text, text);

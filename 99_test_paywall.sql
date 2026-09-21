-- ============================================================================
-- GentsThriftKe -- paid-report DAY PASS acceptance tests (psql only, rolled back at the end)
--
-- One KES 100 payment, once approved, opens every quarter / half-year / year report
-- until midnight (shop time) of the day it was approved. Self-contained: makes its own
-- shops, staff and 2025 sales. Run against a THROWAWAY database only:
--   psql "$ADMIN_DATABASE_URL" -f 99_test_paywall.sql
--
-- Shop P pays. Shop Q is a canary: P's pass must never open Q. Sales sit on awkward
-- edges: 23:30 on 31 March, 00:30 on 1 April (still 31 March in UTC), 23:00 on
-- 30 June and 08:00 on 1 July.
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
\echo '=== without a pass, quarter / half-year / year come back locked, with no money in them ==='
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
SELECT tt('no payment yet',                          rt('quarter','2025-02-10','purchase'), NULL);
SELECT t ('the teaser counts this shop only',        rp('year','2025-02-10','sales_count'), 6);

\echo ''
\echo '=== sending the M-Pesa code: who, and which mistakes are refused ==='
SELECT must_fail('a short code is refused',        $$SELECT sp_request_report('ABC123')$$, '23514');
SELECT must_fail('a code with symbols is refused', $$SELECT sp_request_report('ABC123456!')$$, '23514');
SELECT must_fail('a too-long code is refused',     $$SELECT sp_request_report('ABC12345678')$$, '23514');
SELECT must_fail('a missing code is refused',      $$SELECT sp_request_report(NULL)$$, '23514');
RESET ROLE;
SELECT set_config('app.staff_id', :'pa', true);
SET LOCAL ROLE gt_attendant;
SELECT must_fail('attendant cannot call fn_report',      $$SELECT fn_report('quarter', '2025-02-10')$$, '42501');
SELECT must_fail('attendant cannot send a payment code', $$SELECT sp_request_report('ABC1234567')$$, '42501');
RESET ROLE;

\echo ''
\echo '=== a waiting payment does not unlock; lower case codes are tidied up ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('send the code (typed in lower case, with spaces)', (sp_request_report(' abc1234567 '))->>'status', 'pending');
SELECT tt('quarter still locked while waiting',      rt('quarter','2025-02-10','locked'), 'true');
SELECT tt('...and says the payment is waiting',      rt('quarter','2025-02-10','purchase,status'), 'pending');
SELECT tt('...with the tidied code',                 rt('quarter','2025-02-10','purchase,mpesa_code'), 'ABC1234567');
SELECT tt('the year is still locked',                rt('year','2025-02-10','locked'), 'true');
SELECT must_fail('a second payment cannot wait alongside the first', $$SELECT sp_request_report('XYZ1234567')$$, 'P0001');
RESET ROLE;
SELECT set_config('app.staff_id', :'qo', true);
SET LOCAL ROLE gt_owner;
SELECT must_fail('another shop cannot use the same code', $$SELECT sp_request_report('abc1234567')$$, 'P0001');
SELECT tt('the other shop sees no payment of its own', rt('quarter','2025-02-10','purchase'), NULL);
SELECT t ('the other shop sees its own teaser (1 sale)', rp('quarter','2025-02-10','sales_count'), 1);
RESET ROLE;

\echo ''
\echo '=== the operator approves: every paid report opens for today ==='
SELECT id AS r1 FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending' \gset
SELECT tt('approve (admin connection)',              (sp_decide_report_purchase(:'r1'::uuid, true, NULL, 'Test Operator'))->>'status', 'approved');
SELECT tt('the pass is for today, shop time',        (SELECT valid_on::text FROM report_purchase WHERE id = :'r1'::uuid), ((now() AT TIME ZONE 'Africa/Nairobi')::date)::text);
SELECT must_fail('approving twice is refused',       format($$SELECT sp_decide_report_purchase(%L::uuid, true, NULL, 'x')$$, :'r1'), 'P0001');
SELECT must_fail('rejecting an approved one is refused', format($$SELECT sp_decide_report_purchase(%L::uuid, false, 'no', 'x')$$, :'r1'), 'P0001');
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('Q1 is open',                              rt('quarter','2025-02-10','locked'), NULL);
SELECT tt('Q2 is open too (one pass covers everything)', rt('quarter','2025-05-10','locked'), NULL);
SELECT tt('H1 is open',                              rt('half','2025-02-10','locked'), NULL);
SELECT tt('H2 is open',                              rt('half','2025-09-10','locked'), NULL);
SELECT tt('the year 2025 is open',                   rt('year','2025-06-01','locked'), NULL);
SELECT tt('another year (2024) is open too',         rt('year','2024-06-01','locked'), NULL);
SELECT tt('the answer says the pass is valid today', rt('quarter','2025-02-10','pass_valid_on'), ((now() AT TIME ZONE 'Africa/Nairobi')::date)::text);
SELECT t ('Q1 sales total 1000 + 500',               rp('quarter','2025-02-10','sales,total'), 1500);
SELECT t ('Q1 sales count',                          rp('quarter','2025-02-10','sales,count'), 2);
SELECT t ('Q1 gross profit 1500 - 300',              rp('quarter','2025-02-10','profit,gross'), 1200);
SELECT t ('Q1 money in',                             rp('quarter','2025-02-10','money_in,total'), 1500);
SELECT tt('Q1 period',                               rt('quarter','2025-02-10','period,from') || '..' || rt('quarter','2025-02-10','period,to'), '2025-01-01..2025-03-31');
SELECT tt('Q1 is a full period',                     rt('quarter','2025-02-10','partial'), 'false');
SELECT t ('previous quarter (Q4 2024) sales',        rp('quarter','2025-02-10','previous,sales_total'), 500);
SELECT t ('change vs previous quarter: +200%',       rp('quarter','2025-02-10','change,sales_total'), 200);
SELECT t ('Q2 total = 1 April 00:30 + 30 June 23:00', rp('quarter','2025-05-10','sales,total'), 1400);
SELECT t ('Q1 = January + February + March (free months)',
          rp('month','2025-01-10','sales,total') + rp('month','2025-02-10','sales,total') + rp('month','2025-03-10','sales,total'),
          rp('quarter','2025-02-10','sales,total'));
SELECT t ('Q1 gross = sum of its three months',
          rp('month','2025-01-10','profit,gross') + rp('month','2025-02-10','profit,gross') + rp('month','2025-03-10','profit,gross'),
          rp('quarter','2025-02-10','profit,gross'));
SELECT t ('H1 total',                                rp('half','2025-06-30','sales,total'), 2900);
SELECT tt('H1 period',                               rt('half','2025-06-30','period,from') || '..' || rt('half','2025-06-30','period,to'), '2025-01-01..2025-06-30');
SELECT t ('H1 = Q1 + Q2',                            rp('half','2025-02-01','sales,total'), rp('quarter','2025-02-10','sales,total') + rp('quarter','2025-05-10','sales,total'));
SELECT t ('H1 change vs H2 2024: +480%',             rp('half','2025-06-30','change,sales_total'), 480);
SELECT t ('year total (6 sales)',                    rp('year','2025-12-31','sales,total'), 4400);
SELECT t ('year count',                              rp('year','2025-06-01','sales,count'), 6);
SELECT tt('year period',                             rt('year','2025-06-01','period,from') || '..' || rt('year','2025-06-01','period,to'), '2025-01-01..2025-12-31');
SELECT t ('year = sum of its twelve months',
          (SELECT sum(rp('month', make_date(2025, m, 10), 'sales,total')) FROM generate_series(1,12) m), rp('year','2025-06-01','sales,total'));
SELECT t ('year gross profit = sum of its twelve months',
          (SELECT sum(rp('month', make_date(2025, m, 10), 'profit,gross')) FROM generate_series(1,12) m), rp('year','2025-06-01','profit,gross'));
SELECT t ('year change vs 2024: +780%',              rp('year','2025-06-01','change,sales_total'), 780);
SELECT t ('year: daily totals add up to the sales total',
          (SELECT sum((d->>'total')::numeric) FROM jsonb_array_elements(fn_report('year','2025-06-01')->'daily') d), rp('year','2025-06-01','sales,total'));
SELECT tt('the report names the shop',               rt('year','2025-06-01','shop,name'), 'Paywall Test Shop P');
SELECT tt('the running year is open and partial',    rt('year',NULL,'partial'), 'true');
SELECT t ('...with the elapsed days = day of the year in Nairobi',
          rp('year',NULL,'elapsed_days'), extract(doy FROM (now() AT TIME ZONE 'Africa/Nairobi'))::numeric);
SELECT must_fail('no second payment while today is already open', $$SELECT sp_request_report('NEW1234567')$$, 'P0001');
RESET ROLE;
SELECT set_config('app.staff_id', :'qo', true);
SET LOCAL ROLE gt_owner;
SELECT tt('the OTHER shop is still locked',          rt('quarter','2025-02-10','locked'), 'true');
SELECT tt('...for the year too',                     rt('year','2025-02-10','locked'), 'true');
RESET ROLE;

\echo ''
\echo '=== the pass ends: yesterday''s pass, or one dated tomorrow, opens nothing ==='
UPDATE report_purchase SET valid_on = valid_on - 1 WHERE id = :'r1'::uuid;
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('a pass from yesterday no longer opens Q1', rt('quarter','2025-02-10','locked'), 'true');
SELECT tt('...or the year',                           rt('year','2025-02-10','locked'), 'true');
SELECT tt('the owner is told the earlier pass has ended', rt('quarter','2025-02-10','purchase,status'), 'expired');
SELECT tt('...and which day it was for',              rt('quarter','2025-02-10','purchase,valid_on'), ((now() AT TIME ZONE 'Africa/Nairobi')::date - 1)::text);
SELECT tt('free reports are unaffected',              rt('month','2025-03-15','locked'), NULL);
RESET ROLE;
UPDATE report_purchase SET valid_on = valid_on + 2 WHERE id = :'r1'::uuid;
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('a pass dated tomorrow opens nothing',      rt('quarter','2025-02-10','locked'), 'true');
RESET ROLE;
UPDATE report_purchase SET valid_on = valid_on - 1 WHERE id = :'r1'::uuid;    -- back to today
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('put back to today, it opens again',        rt('quarter','2025-02-10','locked'), NULL);
RESET ROLE;
UPDATE report_purchase SET valid_on = valid_on - 1 WHERE id = :'r1'::uuid;    -- ended for the rest of the tests

\echo ''
\echo '=== a new day needs a new payment (and a used code stays used) ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT must_fail('an old code cannot be used again',  $$SELECT sp_request_report('ABC1234567')$$, 'P0001');
SELECT tt('a fresh code is accepted after the pass ended', (sp_request_report('DAY2234567'))->>'status', 'pending');
RESET ROLE;
SELECT id AS r2 FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending' \gset
SELECT tt('approve the second payment',               (sp_decide_report_purchase(:'r2'::uuid, true, NULL, 'Test Operator'))->>'status', 'approved');
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT t ('the year opens again',                     rp('year','2025-06-01','sales,total'), 4400);
RESET ROLE;
UPDATE report_purchase SET valid_on = valid_on - 2 WHERE id = :'r2'::uuid;    -- ended too

\echo ''
\echo '=== reject with a reason, then try again with the same code ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('send a code',                              (sp_request_report('REJ1234567'))->>'status', 'pending');
RESET ROLE;
SELECT id AS r3 FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending' \gset
SELECT must_fail('rejecting without a reason is refused', format($$SELECT sp_decide_report_purchase(%L::uuid, false, '  ', 'op')$$, :'r3'), 'P0001');
SELECT tt('reject it',                                (sp_decide_report_purchase(:'r3'::uuid, false, 'Amount received was KES 50', 'Test Operator'))->>'status', 'rejected');
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('still locked',                             rt('year','2025-06-01','locked'), 'true');
SELECT tt('...and shows it was rejected',             rt('year','2025-06-01','purchase,status'), 'rejected');
SELECT tt('...with the operator''s reason',           rt('year','2025-06-01','purchase,note'), 'Amount received was KES 50');
SELECT tt('the owner may try again, even with the same code', (sp_request_report('REJ1234567'))->>'status', 'pending');
SELECT tt('the newest payment is the one shown',      rt('year','2025-06-01','purchase,status'), 'pending');
RESET ROLE;
SELECT id AS r4 FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending' \gset
SELECT sp_decide_report_purchase(:'r4'::uuid, true, NULL, 'Test Operator');
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT t ('approved: the half-year opens (H2 = 1500)', rp('half','2025-09-10','sales,total'), 1500);
RESET ROLE;

\echo ''
\echo '=== the day is the SHOP''s day, not Nairobi''s ==='
UPDATE shop SET timezone = 'Pacific/Kiritimati' WHERE id = :'sq';          -- UTC+14
SELECT set_config('app.staff_id', :'qo', true);
SET LOCAL ROLE gt_owner;
SELECT tt('Q sends a code',                           (sp_request_report('KIR1234567'))->>'status', 'pending');
RESET ROLE;
SELECT id AS r5 FROM report_purchase WHERE shop_id = :'sq' AND status = 'pending' \gset
SELECT tt('approve it',                               (sp_decide_report_purchase(:'r5'::uuid, true, NULL, 'Test Operator'))->>'status', 'approved');
SELECT tt('the pass carries that shop''s local date', (SELECT valid_on::text FROM report_purchase WHERE id = :'r5'::uuid), ((now() AT TIME ZONE 'Pacific/Kiritimati')::date)::text);
SELECT set_config('app.staff_id', :'qo', true);
SET LOCAL ROLE gt_owner;
SELECT tt('so Q''s paid reports are open',            rt('quarter','2025-02-10','locked'), NULL);
SELECT t ('Q1 total for Q',                           rp('quarter','2025-02-10','sales,total'), 300);
RESET ROLE;
UPDATE shop SET timezone = 'Africa/Nairobi' WHERE id = :'sq';

\echo ''
\echo '=== nobody but the operator can touch the payments ==='
SELECT t ('owner cannot execute the decision function', has_function_privilege('gt_owner', 'sp_decide_report_purchase(uuid,boolean,text,text)', 'EXECUTE')::int, 0);
SELECT t ('attendant cannot execute the decision function', has_function_privilege('gt_attendant', 'sp_decide_report_purchase(uuid,boolean,text,text)', 'EXECUTE')::int, 0);
SELECT t ('the app login cannot execute the decision function', has_function_privilege('gt_app', 'sp_decide_report_purchase(uuid,boolean,text,text)', 'EXECUTE')::int, 0);
SELECT t ('nobody can call the report core directly', has_function_privilege('gt_owner', 'fn_report_core(uuid,date,date,date,date)', 'EXECUTE')::int, 0);
SELECT t ('owner has no table privileges on payments', (has_table_privilege('gt_owner','report_purchase','SELECT') OR has_table_privilege('gt_owner','report_purchase','INSERT') OR has_table_privilege('gt_owner','report_purchase','UPDATE') OR has_table_privilege('gt_owner','report_purchase','DELETE'))::int, 0);
SELECT t ('attendant has no table privileges on payments', (has_table_privilege('gt_attendant','report_purchase','SELECT') OR has_table_privilege('gt_attendant','report_purchase','INSERT') OR has_table_privilege('gt_attendant','report_purchase','UPDATE'))::int, 0);
SELECT t ('attendant cannot execute the request function', has_function_privilege('gt_attendant', 'sp_request_report(text)', 'EXECUTE')::int, 0);
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT must_fail('owner cannot approve their own payment', $$UPDATE report_purchase SET status = 'approved' WHERE status = 'pending'$$, '42501');
SELECT must_fail('owner cannot insert a pass for themselves', format($$INSERT INTO report_purchase (shop_id, amount, mpesa_code, status, decided_at, valid_on, requested_by) VALUES (%L, 0, 'FRE1234567', 'approved', now(), current_date, %L)$$, :'sp', :'po'), '42501');
SELECT must_fail('owner cannot read the payments table', $$SELECT * FROM report_purchase$$, '42501');
SELECT must_fail('owner cannot call the decision function', format($$SELECT sp_decide_report_purchase(%L::uuid, true, NULL, 'x')$$, :'r1'), '42501');
RESET ROLE;

\echo ''
\echo '=== table rules ==='
SELECT must_fail('an approved payment must have a day', format($$INSERT INTO report_purchase (shop_id, amount, mpesa_code, status, decided_at, requested_by) VALUES (%L, 100, 'TBL1234567', 'approved', now(), %L)$$, :'sp', :'po'), '23514');
SELECT must_fail('a waiting payment must not have a day', format($$INSERT INTO report_purchase (shop_id, amount, mpesa_code, requested_by, valid_on) VALUES (%L, 100, 'TBL2234567', %L, current_date)$$, :'sp', :'po'), '23514');
SELECT must_fail('a waiting payment must not carry a decision time', format($$INSERT INTO report_purchase (shop_id, amount, mpesa_code, requested_by, decided_at) VALUES (%L, 100, 'TBL3234567', %L, now())$$, :'sp', :'po'), '23514');
SELECT must_fail('a code must be 10 capital letters/digits', format($$INSERT INTO report_purchase (shop_id, amount, mpesa_code, requested_by) VALUES (%L, 100, 'bad', %L)$$, :'sp', :'po'), '23514');
SELECT must_fail('only one payment can wait per shop', format($$INSERT INTO report_purchase (shop_id, amount, mpesa_code, requested_by) VALUES (%L, 100, 'ONE1234567', %L), (%L, 100, 'ONE2234567', %L)$$, :'sp', :'po', :'sp', :'po'), '23505');
SELECT must_fail('two passes for one shop on one day cannot exist', format($$INSERT INTO report_purchase (shop_id, amount, mpesa_code, status, decided_at, valid_on, requested_by) SELECT shop_id, 100, 'DUP1234567', 'approved', now(), valid_on, requested_by FROM report_purchase WHERE id = %L::uuid$$, :'r4'), '23505');
SELECT must_fail('two live uses of one code cannot exist', format($$INSERT INTO report_purchase (shop_id, amount, mpesa_code, requested_by) VALUES (%L, 100, 'DAY2234567', %L)$$, :'sq', :'qo'), '23505');

\echo ''
\echo '=== everything is written to the audit log ==='
SELECT t ('requests are audited',   (SELECT count(*) FROM audit_log WHERE table_name = 'report_purchase' AND row_id IN (SELECT id::text FROM report_purchase WHERE shop_id IN (:'sp', :'sq')) AND action = 'REPORT_REQUESTED')::int, 5);
SELECT t ('approvals are audited (operator, never the owner)', (SELECT count(*) FROM audit_log WHERE table_name = 'report_purchase' AND row_id IN (SELECT id::text FROM report_purchase WHERE shop_id IN (:'sp', :'sq')) AND action = 'REPORT_APPROVED' AND actor IS NULL AND after->>'operator' = 'Test Operator' AND after->>'valid_on' IS NOT NULL)::int, 4);
SELECT t ('the rejection is audited with its note', (SELECT count(*) FROM audit_log WHERE table_name = 'report_purchase' AND row_id IN (SELECT id::text FROM report_purchase WHERE shop_id IN (:'sp', :'sq')) AND action = 'REPORT_REJECTED' AND after->>'note' = 'Amount received was KES 50')::int, 1);

DROP FUNCTION rp(text, date, text);
DROP FUNCTION rt(text, date, text);
DROP FUNCTION must_fail(text, text, text);

ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);
DROP FUNCTION IF EXISTS tt(text, text, text);

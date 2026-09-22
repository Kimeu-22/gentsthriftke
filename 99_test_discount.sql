-- ============================================================================
-- GentsThriftKe -- sale discount acceptance tests (psql only, rolled back at the end)
--
-- A discount is money the customer was not charged: it is on the sale, it is not a payment
-- and it is not a debt. Run against a THROWAWAY database only:
--   psql "$ADMIN_DATABASE_URL" -f 99_test_discount.sql
-- ============================================================================

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got IS NOT DISTINCT FROM want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 66) || 'got ' || COALESCE(got::text,'null') || '  want ' || COALESCE(want::text,'null');
$$;
CREATE OR REPLACE FUNCTION tt(label text, got text, want text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got IS NOT DISTINCT FROM want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 66) || 'got ' || COALESCE(got,'null') || '  want ' || COALESCE(want,'null');
$$;

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;

\set sd 'c0000001-0000-4000-8000-000000000001'
\set se 'c0000002-0000-4000-8000-000000000002'
\set od 'c1000001-0000-4000-8000-000000000001'
\set ad 'c1000002-0000-4000-8000-000000000002'
\set oe 'c1000003-0000-4000-8000-000000000003'
\set c2 'c2000000-0000-4000-8000-000000000002'

INSERT INTO shop (id, name) VALUES (:'sd', 'Discount Test Shop D'), (:'se', 'Discount Test Shop E');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'od', 'D Owner',     '254766100001', 'owner',     crypt('1234', gen_salt('bf')), :'sd', true),
  (:'ad', 'D Attendant', '254766100002', 'attendant', crypt('5678', gen_salt('bf')), :'sd', true),
  (:'oe', 'E Owner',     '254766100003', 'owner',     crypt('1234', gen_salt('bf')), :'se', true);
INSERT INTO product (name, category, sell_price, active, shop_id) VALUES
  ('DTee', 'Casual', 500, true, :'sd'), ('DShirt', 'Casual', 900, true, :'sd'), ('ETee', 'Casual', 500, true, :'se');
INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id, occurred_at)
SELECT p.id, 100, v.c, 'delivery', o.id, p.shop_id, '2025-05-01 09:00+03'
  FROM product p JOIN (VALUES ('DTee', 100), ('DShirt', 200), ('ETee', 100)) v(n, c) ON v.n = p.name
  JOIN staff o ON o.shop_id = p.shop_id AND o.role = 'owner';
SELECT id AS tee FROM product WHERE name = 'DTee'   \gset
SELECT id AS shirt FROM product WHERE name = 'DShirt' \gset
SELECT id AS etee FROM product WHERE name = 'ETee'   \gset

CREATE FUNCTION must_fail(label text, stmt text, want_state text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'FAIL  ' || label || '  (no error)';
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want_state THEN 'PASS  ' ELSE 'FAIL  ' END || rpad(label, 66) || SQLSTATE || ': ' || SQLERRM;
END $$;
CREATE FUNCTION line(p uuid, q int, price numeric) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  SELECT jsonb_build_object('product_id', p, 'qty', q, 'unit_price', price) $$;
CREATE FUNCTION pay(m text, a numeric) RETURNS jsonb LANGUAGE sql VOLATILE AS $$
  SELECT jsonb_build_object('client_uuid', gen_random_uuid(), 'method', m, 'amount', a) $$;

\echo ''
\echo '=== recording sales as an attendant (the real role) ==='
SELECT set_config('app.staff_id', :'ad', true);
SET LOCAL ROLE gt_attendant;
-- S1: an old-style call with no discount arguments at all (what a phone queued before this release sends)
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'tee'::uuid,1,500)), jsonb_build_array(pay('cash',500)),
                      NULL, NULL, '2025-06-10 09:00+03', 'dc-S1') AS s1 \gset
-- S2: two tees, KES 150 off, paid in full: the exact case from the shop
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'tee'::uuid,2,500)), jsonb_build_array(pay('cash',850)),
                      NULL, NULL, '2025-06-10 10:00+03', 'dc-S2', 150, 'Regular customer') AS s2 \gset
-- S3: a discount AND a real debt: 900 - 100 = 800, paid 500, KES 300 still owed
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'shirt'::uuid,1,900)), jsonb_build_array(pay('mpesa',500)),
                      'Amina', NULL, '2025-06-10 11:00+03', 'dc-S3', 100, 'Two shirts last week') AS s3 \gset
-- S4: a discount with no reason typed (an old queued sale must not be lost)
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'tee'::uuid,1,500)), jsonb_build_array(pay('cash',450)),
                      NULL, NULL, '2025-06-10 12:00+03', 'dc-S4', 50) AS s4 \gset
-- S5: no discount but a reason typed: the reason is not kept
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'tee'::uuid,1,500)), jsonb_build_array(pay('cash',500)),
                      NULL, NULL, '2025-06-10 13:00+03', 'dc-S5', 0, 'ignored') AS s5 \gset
-- S6: a discount with a fraction of a shilling
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'tee'::uuid,1,500)), jsonb_build_array(pay('cash',466.66)),
                      NULL, NULL, '2025-06-10 14:00+03', 'dc-S6', 33.335, 'Round it') AS s6 \gset
RESET ROLE;
SELECT tt('S1 (old style call) has no discount',      (SELECT discount::text FROM sale WHERE id = :'s1'::uuid), '0.00');
SELECT tt('S2 stores the KES 150 discount',           (SELECT discount::text FROM sale WHERE id = :'s2'::uuid), '150.00');
SELECT tt('...with its reason',                       (SELECT discount_reason FROM sale WHERE id = :'s2'::uuid), 'Regular customer');
SELECT tt('S4 keeps a reasonless discount, flagged',  (SELECT discount_reason FROM sale WHERE id = :'s4'::uuid), 'No reason given');
SELECT tt('S5 drops a reason that has no discount',   (SELECT discount_reason FROM sale WHERE id = :'s5'::uuid), NULL);
SELECT tt('S6 rounds the discount to the cent',       (SELECT discount::text FROM sale WHERE id = :'s6'::uuid), '33.34');
SELECT t ('the line prices are the real prices (2 x 500)', (SELECT sum(qty*unit_price) FROM sale_line WHERE sale_id = :'s2'::uuid), 1000);
SELECT t ('stock left the shelf for the full quantity', (SELECT -sum(qty_delta) FROM stock_movement WHERE sale_id = :'s2'::uuid), 2);
SELECT t ('the discount is not stored as a payment',  (SELECT sum(amount) FROM payment WHERE sale_id = :'s2'::uuid), 850);
SELECT t ('...and there is exactly one payment',      (SELECT count(*) FROM payment WHERE sale_id = :'s2'::uuid)::int, 1);
SELECT t ('the discount is audited when the sale is recorded', (SELECT count(*) FROM audit_log WHERE table_name = 'sale' AND row_id = :'s2' AND (after->>'discount')::numeric = 150)::int, 1);

\echo ''
\echo '=== what the sale totals now mean (v_sale_totals) ==='
SELECT set_config('app.staff_id', :'od', true);
SET LOCAL ROLE gt_owner;
SELECT t ('S2 total is what the customer was charged',   (SELECT total FROM v_sale_totals WHERE sale_id = :'s2'::uuid), 850);
SELECT t ('S2 paid',                                     (SELECT paid FROM v_sale_totals WHERE sale_id = :'s2'::uuid), 850);
SELECT t ('S2 balance is 0: a discount is not a debt',   (SELECT balance FROM v_sale_totals WHERE sale_id = :'s2'::uuid), 0);
SELECT t ('S2 discount is visible',                      (SELECT discount FROM v_sale_totals WHERE sale_id = :'s2'::uuid), 150);
SELECT t ('S2 gross profit = 850 - 2 x 100 cost',        (SELECT gross_profit FROM v_sale_totals WHERE sale_id = :'s2'::uuid), 650);
SELECT t ('S3 total 900 - 100',                          (SELECT total FROM v_sale_totals WHERE sale_id = :'s3'::uuid), 800);
SELECT t ('S3 still owes the real KES 300',              (SELECT balance FROM v_sale_totals WHERE sale_id = :'s3'::uuid), 300);
SELECT t ('S6 balance is 0 after the rounded discount',  (SELECT balance FROM v_sale_totals WHERE sale_id = :'s6'::uuid), 0);
SELECT t ('the debtors list holds only the real debt',   (SELECT count(*) FROM v_debtors)::int, 1);
SELECT t ('...KES 300',                                  (SELECT balance FROM v_debtors LIMIT 1), 300);
SELECT t ('the month P&L sales are net of discounts',    (SELECT sales FROM v_month_pnl WHERE period = '2025-06-01'), 3566.66);
RESET ROLE;

\echo ''
\echo '=== refused: negative, more than the sale, and edits after the fact ==='
SELECT set_config('app.staff_id', :'ad', true);
SET LOCAL ROLE gt_attendant;
SELECT must_fail('a negative discount is refused', format($$SELECT sp_record_sale(gen_random_uuid(), %L::uuid, jsonb_build_array(line(%L::uuid,1,500)), '[]'::jsonb, NULL, NULL, now(), NULL, -1, 'x')$$, :'ad', :'tee'), '23514');
SELECT must_fail('a discount bigger than the sale is refused', format($$SELECT sp_record_sale(%L::uuid, %L::uuid, jsonb_build_array(line(%L::uuid,1,500)), '[]'::jsonb, NULL, NULL, now(), NULL, 600, 'x')$$, :'c2', :'ad', :'tee'), '23514');
SELECT must_fail('an attendant cannot change a discount afterwards', $$UPDATE sale SET discount = 0$$, '42501');
RESET ROLE;
SELECT t ('the refused sale left nothing behind (no sale row)', (SELECT count(*) FROM sale WHERE client_uuid = :'c2'::uuid)::int, 0);
SELECT t ('...and no stock moved for it',              (SELECT count(*) FROM stock_movement WHERE staff_id = :'ad' AND note IS NULL AND reason = 'sale' AND occurred_at > now() - interval '1 minute')::int, 0);
SELECT client_uuid AS s2uuid FROM sale WHERE id = :'s2'::uuid \gset
SELECT set_config('app.staff_id', :'ad', true);
SET LOCAL ROLE gt_attendant;
SELECT tt('replaying a queued sale returns the same sale', (SELECT sp_record_sale(:'s2uuid'::uuid, :'ad', jsonb_build_array(line(:'tee'::uuid,2,500)), jsonb_build_array(pay('cash',850)), NULL, NULL, '2025-06-10 10:00+03', 'dc-S2', 150, 'Regular customer'))::text, :'s2');
RESET ROLE;
SELECT t ('...without a second sale row',              (SELECT count(*) FROM sale WHERE note = 'dc-S2')::int, 1);
SELECT must_fail('the table itself refuses a discount with no reason', format($$INSERT INTO sale (client_uuid, staff_id, shop_id, discount) VALUES (gen_random_uuid(), %L, %L, 10)$$, :'ad', :'sd'), '23514');
SELECT must_fail('the table itself refuses a negative discount',       format($$INSERT INTO sale (client_uuid, staff_id, shop_id, discount, discount_reason) VALUES (gen_random_uuid(), %L, %L, -5, 'x')$$, :'ad', :'sd'), '23514');

\echo ''
\echo '=== another shop''s discount never reaches this shop ==='
SELECT set_config('app.staff_id', :'oe', true);
SET LOCAL ROLE gt_owner;
SELECT sp_record_sale(gen_random_uuid(), :'oe', jsonb_build_array(line(:'etee'::uuid,1,500)), jsonb_build_array(pay('cash',400)), NULL, NULL, '2025-06-10 15:00+03', 'dc-E1', 100, 'Other shop') AS e1 \gset
RESET ROLE;

\echo ''
\echo '=== the day summary (owner) ==='
SELECT set_config('app.staff_id', :'od', true);
SET LOCAL ROLE gt_owner;
SELECT t ('day: sales count',                         (fn_day_summary('2025-06-10')->'sales'->>'count')::numeric, 6);
SELECT t ('day: sales total is what was charged',     (fn_day_summary('2025-06-10')->'sales'->>'total')::numeric, 3566.66);
SELECT t ('day: discounts given',                     (fn_day_summary('2025-06-10')->'sales'->>'discounts')::numeric, 333.34);
SELECT t ('day: sales with a discount',               (fn_day_summary('2025-06-10')->'sales'->>'discount_count')::numeric, 4);
SELECT t ('day: only the real debt is owed (S3)',     (fn_day_summary('2025-06-10')->'credit_owed'->>'amount')::numeric, 300);
SELECT t ('day: one sale is on credit',               (fn_day_summary('2025-06-10')->'credit_owed'->>'count')::numeric, 1);
SELECT t ('day: cash in is cash actually received',   (fn_day_summary('2025-06-10')->'cash'->>'cash_in')::numeric, 2766.66);
SELECT t ('day: money in all methods',                (fn_day_summary('2025-06-10')->'money_in'->'all'->>'total')::numeric, 3266.66);
SELECT t ('day: expected cash counts no discount as cash', (fn_day_summary('2025-06-10')->'cash'->>'expected')::numeric, 2766.66);
RESET ROLE;

\echo ''
\echo '=== the June report (owner) ==='
SELECT set_config('app.staff_id', :'od', true);
SET LOCAL ROLE gt_owner;
SELECT t ('report: sales total',                      (fn_report('month','2025-06-15')->'sales'->>'total')::numeric, 3566.66);
SELECT t ('report: sales count',                      (fn_report('month','2025-06-15')->'sales'->>'count')::numeric, 6);
SELECT t ('report: discounts given',                  (fn_report('month','2025-06-15')->'sales'->>'discounts')::numeric, 333.34);
SELECT t ('report: sales that had a discount',        (fn_report('month','2025-06-15')->'sales'->>'discount_count')::numeric, 4);
SELECT t ('report: gross profit = charged - cost (800)', (fn_report('month','2025-06-15')->'profit'->>'gross')::numeric, 2766.66);
SELECT t ('report: money in',                         (fn_report('month','2025-06-15')->'money_in'->>'total')::numeric, 3266.66);
SELECT t ('report: owed at the end is only the real debt', (fn_report('month','2025-06-15')->'debt'->>'owed_end')::numeric, 300);
SELECT t ('report: new credit is only the real debt', (fn_report('month','2025-06-15')->'debt'->>'new_credit')::numeric, 300);
SELECT t ('report: debt identity holds (start + new - cleared - voided = end)',
         (fn_report('month','2025-06-15')->'debt'->>'owed_start')::numeric + (fn_report('month','2025-06-15')->'debt'->>'new_credit')::numeric
         - (fn_report('month','2025-06-15')->'debt'->>'cleared')::numeric - (fn_report('month','2025-06-15')->'debt'->>'voided')::numeric,
         (fn_report('month','2025-06-15')->'debt'->>'owed_end')::numeric);
SELECT t ('report: attendant totals add up to the sales total',
         (SELECT sum((a->>'total')::numeric) FROM jsonb_array_elements(fn_report('month','2025-06-15')->'attendants') a), 3566.66);
SELECT t ('report: the daily chart adds up to the sales total',
         (SELECT sum((d->>'total')::numeric) FROM jsonb_array_elements(fn_report('month','2025-06-15')->'daily') d), 3566.66);
SELECT t ('report: the next month compares against this net figure',
         (fn_report('month','2025-07-15')->'previous'->>'sales_total')::numeric, 3566.66);
SELECT t ('report: the other shop''s discount is not in this report', (fn_report('month','2025-06-15')->'sales'->>'discounts')::numeric, 333.34);
RESET ROLE;

\echo ''
\echo '=== a later payment clears only the real debt ==='
SELECT set_config('app.staff_id', :'ad', true);
SET LOCAL ROLE gt_attendant;
INSERT INTO payment (sale_id, client_uuid, method, amount, staff_id, shop_id, received_at)
VALUES (:'s3'::uuid, gen_random_uuid(), 'cash', 300, :'ad', :'sd', '2025-07-02 10:00+03');
RESET ROLE;
SELECT set_config('app.staff_id', :'od', true);
SET LOCAL ROLE gt_owner;
SELECT t ('S3 is now fully settled at KES 800 charged',  (SELECT balance FROM v_sale_totals WHERE sale_id = :'s3'::uuid), 0);
SELECT t ('the debtors list is empty',                   (SELECT count(*) FROM v_debtors)::int, 0);
SELECT t ('July report: debt cleared is the 300',        (fn_report('month','2025-07-15')->'debt'->>'cleared')::numeric, 300);
SELECT t ('July report: owed at the end is 0',           (fn_report('month','2025-07-15')->'debt'->>'owed_end')::numeric, 0);
RESET ROLE;

\echo ''
\echo '=== voiding a discounted sale ==='
SELECT set_config('app.staff_id', :'ad', true);
SET LOCAL ROLE gt_attendant;
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'tee'::uuid,2,500)), jsonb_build_array(pay('cash',800)), NULL, NULL, now(), 'dc-S7', 200, 'Bulk') AS s7 \gset
RESET ROLE;
SELECT set_config('app.staff_id', :'od', true);
SET LOCAL ROLE gt_owner;
SELECT sp_void_sale(:'s7'::uuid, :'od'::uuid, 'Customer changed mind', 300);
SELECT t ('the void value is what was charged (1000 - 200)', (fn_day_summary(NULL)->'voids'->>'value')::numeric, 800);
SELECT t ('the refund is capped by cash paid, not the discount', (SELECT amount FROM cash_out WHERE sale_id = :'s7'::uuid), 300);
SELECT must_fail('a refund above the cash paid is still refused', format($$SELECT sp_void_sale(%L::uuid, %L::uuid, 'x', 900)$$, :'s2', :'od'), '23514');
RESET ROLE;

\echo ''
\echo '=== clearing an already-recorded debt as a discount (sp_waive_debt) ==='
SELECT set_config('app.staff_id', :'ad', true);
SET LOCAL ROLE gt_attendant;
-- S8: a real debt, no discount at the till: 2 x 500, paid 600, KES 400 owed
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'tee'::uuid,2,500)), jsonb_build_array(pay('cash',600)), 'Wanjiru', NULL, '2025-08-05 09:00+03', 'dc-S8') AS s8 \gset
-- S10: another real debt, KES 500 owed, for a partial waiver
SELECT sp_record_sale(gen_random_uuid(), :'ad', jsonb_build_array(line(:'shirt'::uuid,1,900)), jsonb_build_array(pay('mpesa',400)), 'Otieno', NULL, '2025-08-05 10:00+03', 'dc-S10') AS s10 \gset
RESET ROLE;
SELECT t ('S8 owes the real KES 400 before any waiver', (SELECT balance FROM v_sale_totals WHERE sale_id = :'s8'::uuid), 400);

SELECT set_config('app.staff_id', :'ad', true);
SET LOCAL ROLE gt_attendant;
SELECT must_fail('an attendant cannot waive a debt', format($$SELECT sp_waive_debt(gen_random_uuid(), %L::uuid, %L::uuid, 400, 'x')$$, :'s8', :'ad'), '42501');
RESET ROLE;

SELECT set_config('app.staff_id', :'od', true);
SET LOCAL ROLE gt_owner;
SELECT must_fail('a reason is required to waive a debt', format($$SELECT sp_waive_debt(gen_random_uuid(), %L::uuid, %L::uuid, 400, '')$$, :'s8', :'od'), '23514');
SELECT must_fail('a zero waiver is refused', format($$SELECT sp_waive_debt(gen_random_uuid(), %L::uuid, %L::uuid, 0, 'x')$$, :'s8', :'od'), '23514');
SELECT must_fail('waiving more than is owed is refused', format($$SELECT sp_waive_debt(gen_random_uuid(), %L::uuid, %L::uuid, 401, 'x')$$, :'s8', :'od'), '23514');
SELECT must_fail('the owner cannot waive another shop''s sale', format($$SELECT sp_waive_debt(gen_random_uuid(), %L::uuid, %L::uuid, 100, 'x')$$, :'e1', :'od'), 'P0001');

\set w1 'd0000001-0000-4000-8000-000000000001'
SELECT sp_waive_debt(:'w1'::uuid, :'s8'::uuid, :'od'::uuid, 400, 'Agreed a discount after the sale, not a debt');
SELECT t ('S8 discount is now the waived amount',      (SELECT discount FROM sale WHERE id = :'s8'::uuid), 400);
SELECT tt('...with the waiver''s reason',              (SELECT discount_reason FROM sale WHERE id = :'s8'::uuid), 'Agreed a discount after the sale, not a debt');
SELECT t ('S8 balance is now 0',                       (SELECT balance FROM v_sale_totals WHERE sale_id = :'s8'::uuid), 0);
SELECT t ('S8 is no longer in the debtors list',       (SELECT count(*) FROM v_debtors WHERE sale_id = :'s8'::uuid)::int, 0);
SELECT t ('the waiver is recorded once',               (SELECT count(*) FROM debt_waiver WHERE sale_id = :'s8'::uuid)::int, 1);
SELECT t ('...for the amount waived',                  (SELECT amount FROM debt_waiver WHERE sale_id = :'s8'::uuid), 400);
SELECT t ('the payment table is untouched (still 1)',  (SELECT count(*) FROM payment WHERE sale_id = :'s8'::uuid)::int, 1);
SELECT t ('the audit log shows the discount change',   (SELECT count(*) FROM audit_log WHERE table_name = 'sale' AND row_id = :'s8' AND (after->>'discount')::numeric = 400)::int, 1);

-- replaying the same client_uuid (a retried request) must not double the discount
SELECT sp_waive_debt(:'w1'::uuid, :'s8'::uuid, :'od'::uuid, 400, 'Agreed a discount after the sale, not a debt');
SELECT t ('a replayed waiver does not double the discount', (SELECT discount FROM sale WHERE id = :'s8'::uuid), 400);
SELECT t ('...and leaves only one waiver row',              (SELECT count(*) FROM debt_waiver WHERE sale_id = :'s8'::uuid)::int, 1);
SELECT must_fail('now nothing is left to waive on S8', format($$SELECT sp_waive_debt(gen_random_uuid(), %L::uuid, %L::uuid, 1, 'x')$$, :'s8', :'od'), '23514');

-- S10: a partial waiver leaves the rest as a real debt
SELECT sp_waive_debt(gen_random_uuid(), :'s10'::uuid, :'od'::uuid, 200, 'Part of it was a loyalty discount');
SELECT t ('S10 balance drops by only the waived part (500-200)', (SELECT balance FROM v_sale_totals WHERE sale_id = :'s10'::uuid), 300);
SELECT t ('S10 still shows the real remaining debt',             (SELECT balance FROM v_debtors WHERE sale_id = :'s10'::uuid), 300);
SELECT t ('the debtors list now holds only S10',                 (SELECT count(*) FROM v_debtors)::int, 1);
RESET ROLE;

DROP FUNCTION must_fail(text, text, text);
DROP FUNCTION line(uuid, int, numeric);
DROP FUNCTION pay(text, numeric);
ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);
DROP FUNCTION IF EXISTS tt(text, text, text);

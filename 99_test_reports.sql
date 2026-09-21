-- ============================================================================
-- GentsThriftKe — owner report acceptance tests (psql only, rolled back at the end)
--
-- Self-contained: makes its own shops, staff, stock, sales, payments and bills.
-- Run against a THROWAWAY database only:
--   psql "$ADMIN_DATABASE_URL" -f 99_test_reports.sql
--
-- Shop R (the shop under test) has March 2026 activity designed to hit every
-- trap: a sale at 00:30 Nairobi on 1 March (still 28 Feb in UTC), a voided sale,
-- a sale voided AFTER the period, a debt cleared later, a payment landing after
-- the period, a backfill-style sale with no stock movement and zero cost, mixed
-- case categories, an inactive product and a deactivated attendant.
-- Shop V is a second shop: a canary that must never leak into R, and the shop
-- whose month must equal v_month_pnl.
-- ============================================================================

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got = want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 58) || 'got ' || COALESCE(got::text,'null')
      || '  want ' || COALESCE(want::text,'null');
$$;

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;

\set sr 'f0000001-0000-4000-8000-000000000001'
\set sv 'f0000002-0000-4000-8000-000000000002'
\set ro 'f1000001-0000-4000-8000-000000000001'
\set ra 'f1000002-0000-4000-8000-000000000002'
\set rb 'f1000003-0000-4000-8000-000000000003'
\set vo 'f1000004-0000-4000-8000-000000000004'

INSERT INTO shop (id, name) VALUES (:'sr', 'Report Test Shop R'), (:'sv', 'Report Test Shop V');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ro', 'R Owner',       '254733000001', 'owner',     crypt('1234', gen_salt('bf')), :'sr', true),
  (:'ra', 'R Attendant',   '254733000002', 'attendant', crypt('5678', gen_salt('bf')), :'sr', true),
  (:'rb', 'R Former Att.', '254733000003', 'attendant', crypt('5678', gen_salt('bf')), :'sr', false),
  (:'vo', 'V Owner',       '254733000004', 'owner',     crypt('1234', gen_salt('bf')), :'sv', true);

INSERT INTO product (name, category, sell_price, active, shop_id) VALUES
  ('Tee',      'Casual',  500, true,  :'sr'),
  ('Shirt',    'casual ', 900, true,  :'sr'),      -- mixed case + trailing space: must group with 'Casual'
  ('Old Coat', 'Coats',  2000, true,  :'sr'),
  ('Ghost',    'Casual',  100, false, :'sr'),      -- inactive: never in slow stock
  ('VTee',     'Casual',  300, true,  :'sv');

-- ---- stock in first (the no-negative-stock trigger is immediate here)
INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id, occurred_at)
SELECT p.id, v.q, v.c, v.r::movement_reason, :'ro', :'sr', v.at::timestamptz
  FROM (VALUES ('Tee',20,100,'delivery','2026-02-10 09:00+03'), ('Shirt',10,200,'delivery','2026-02-10 09:00+03'),
               ('Old Coat',5,300,'delivery','2025-12-01 09:00+03'), ('Ghost',3,50,'opening_balance','2026-01-05 09:00+03')) v(n,q,c,r,at)
  JOIN product p ON p.name = v.n AND p.shop_id = :'sr';
INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id, occurred_at)
SELECT p.id, 50, 100, 'delivery', :'vo', :'sv', '2026-03-02 09:00+03' FROM product p WHERE p.name = 'VTee' AND p.shop_id = :'sv';

-- ---- shop R sales. Voided ones carry the void columns.
INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note, customer_phone) VALUES
  (gen_random_uuid(), :'ra', :'sr', '2026-03-01 00:30+03', 'rp-S1',  NULL),
  (gen_random_uuid(), :'ro', :'sr', '2026-03-05 10:00+03', 'rp-S2',  '254799999999'),
  (gen_random_uuid(), :'rb', :'sr', '2026-03-10 12:00+03', 'rp-S3',  NULL),
  (gen_random_uuid(), :'ro', :'sr', '2026-03-12 10:00+03', 'rp-S4',  NULL),
  (gen_random_uuid(), :'ro', :'sr', '2026-03-25 10:00+03', 'rp-S7',  NULL),
  (gen_random_uuid(), :'ro', :'sr', '2026-02-20 10:00+03', 'rp-S6',  NULL),
  (gen_random_uuid(), :'ro', :'sr', '2026-04-01 10:00+03', 'rp-S9',  NULL);
INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note, status, voided_by, voided_at, void_reason) VALUES
  (gen_random_uuid(), :'ro', :'sr', '2026-03-15 10:00+03', 'rp-S5',  'void', :'ro', '2026-03-20 10:00+03', 'test'),
  (gen_random_uuid(), :'ro', :'sr', '2026-03-28 10:00+03', 'rp-S10', 'void', :'ro', '2026-04-05 10:00+03', 'test'),
  (gen_random_uuid(), :'ro', :'sr', '2026-02-25 10:00+03', 'rp-S8',  'void', :'ro', '2026-03-18 10:00+03', 'test');

INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
SELECT s.id, p.id, v.q, v.pr, v.c
  FROM (VALUES ('rp-S1','Tee',2,500,100), ('rp-S2','Shirt',1,900,200), ('rp-S2','Tee',1,500,100),
               ('rp-S3','Shirt',2,900,200), ('rp-S4','Tee',1,600,0), ('rp-S5','Tee',1,500,100),
               ('rp-S7','Tee',1,500,100), ('rp-S10','Tee',1,500,100), ('rp-S6','Shirt',1,900,200),
               ('rp-S8','Tee',1,500,100), ('rp-S9','Tee',1,500,100)) v(note,pn,q,pr,c)
  JOIN sale s    ON s.note = v.note AND s.shop_id = :'sr'
  JOIN product p ON p.name = v.pn   AND p.shop_id = :'sr';

INSERT INTO payment (sale_id, client_uuid, method, amount, received_at, staff_id, shop_id)
SELECT s.id, gen_random_uuid(), v.m::pay_method, v.a, v.at::timestamptz, s.staff_id, :'sr'
  FROM (VALUES ('rp-S1','cash',1000,'2026-03-01 00:30+03'),
               ('rp-S2','mpesa',900,'2026-03-05 10:00+03'), ('rp-S2','bank',200,'2026-03-05 10:00+03'),
               ('rp-S3','cash',500,'2026-03-10 12:00+03'),
               ('rp-S4','cash',600,'2026-03-12 10:00+03'),
               ('rp-S5','cash',500,'2026-03-15 10:00+03'),
               ('rp-S6','cash',200,'2026-02-20 10:00+03'), ('rp-S6','cash',400,'2026-03-08 12:00+03'),
               ('rp-S7','cash',200,'2026-04-02 10:00+03'),
               ('rp-S8','cash',100,'2026-02-25 10:00+03'), ('rp-S8','cash',50,'2026-03-03 10:00+03'),
               ('rp-S9','cash',500,'2026-04-01 10:00+03')) v(note,m,a,at)
  JOIN sale s ON s.note = v.note AND s.shop_id = :'sr';

-- ---- stock out for the sales that have movements (S4 is backfill-style: none) and the voids
INSERT INTO stock_movement (product_id, qty_delta, reason, sale_id, staff_id, shop_id, occurred_at)
SELECT l.product_id, -l.qty, 'sale', s.id, s.staff_id, :'sr', s.occurred_at
  FROM sale s JOIN sale_line l ON l.sale_id = s.id
 WHERE s.shop_id = :'sr' AND s.note IN ('rp-S1','rp-S2','rp-S3','rp-S5','rp-S6','rp-S7','rp-S8','rp-S9','rp-S10');
INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, sale_id, staff_id, shop_id, occurred_at)
SELECT l.product_id, l.qty, 100, 'sale_void', s.id, :'ro', :'sr', s.voided_at
  FROM sale s JOIN sale_line l ON l.sale_id = s.id
 WHERE s.shop_id = :'sr' AND s.note IN ('rp-S5','rp-S8','rp-S10');

-- ---- bills and cash-outs
INSERT INTO bill (period, name, amount, due_date, paid_at, paid_by, shop_id) VALUES
  ('2026-03-01', 'Rent',     1000, '2026-03-05', '2026-03-06 10:00+03', :'ro', :'sr'),
  ('2026-03-01', 'WiFi',      200, '2026-03-10', NULL, NULL, :'sr'),
  ('2026-02-01', 'Feb Rent',  500, '2026-02-05', '2026-03-04 10:00+03', :'ro', :'sr'),
  ('2026-03-01', 'VRent',     250, '2026-03-05', NULL, NULL, :'sv');
INSERT INTO cash_out (client_uuid, shop_id, amount, reason, note, sale_id, staff_id, occurred_at)
SELECT gen_random_uuid(), :'sr', v.a, v.r, v.n, (SELECT id FROM sale WHERE note = 'rp-S5' AND shop_id = :'sr' AND v.r = 'refund'), :'ro', v.at::timestamptz
  FROM (VALUES (2000,'bank_drop','bank','2026-03-10 15:00+03'), (300,'supplier','x','2026-03-12 15:00+03'),
               (100,'supplier','x','2026-03-13 15:00+03'), (500,'refund','Void: test','2026-03-20 10:00+03'),
               (999,'supplier','x','2026-04-02 15:00+03')) v(a,r,n,at);

-- ---- shop V: mid-month sales only, so the UTC month cannot differ from the Nairobi month
INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note) VALUES
  (gen_random_uuid(), :'vo', :'sv', '2026-03-10 12:00+03', 'rp-Va'),
  (gen_random_uuid(), :'vo', :'sv', '2026-03-20 15:00+03', 'rp-Vb');
INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note, status, voided_by, voided_at, void_reason) VALUES
  (gen_random_uuid(), :'vo', :'sv', '2026-03-22 12:00+03', 'rp-Vc', 'void', :'vo', '2026-03-23 12:00+03', 'test');
INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
SELECT s.id, (SELECT id FROM product WHERE name = 'VTee' AND shop_id = :'sv'), v.q, v.pr, 100
  FROM (VALUES ('rp-Va',2,300), ('rp-Vb',1,500), ('rp-Vc',1,300)) v(note,q,pr)
  JOIN sale s ON s.note = v.note AND s.shop_id = :'sv';
INSERT INTO payment (sale_id, client_uuid, method, amount, received_at, staff_id, shop_id)
SELECT s.id, gen_random_uuid(), v.m::pay_method, v.a, v.at::timestamptz, :'vo', :'sv'
  FROM (VALUES ('rp-Va','cash',600,'2026-03-10 12:00+03'), ('rp-Vb','mpesa',300,'2026-03-20 15:00+03'),
               ('rp-Vc','cash',300,'2026-03-22 12:00+03')) v(note,m,a,at)
  JOIN sale s ON s.note = v.note AND s.shop_id = :'sv';

-- numeric / text readers for one report path, run under whichever role and session is active
CREATE FUNCTION rp(g text, d date, path text) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT (fn_report(g, d) #>> string_to_array(path, ','))::numeric $$;
CREATE FUNCTION rt(g text, d date, path text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT fn_report(g, d) #>> string_to_array(path, ',') $$;

\echo ''
\echo '=== reports: shop R, March 2026 (owner, through the real role and RLS) ==='
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;

\echo '    --- sales, items, profit ---'
SELECT t('sales count (voids excluded)',           rp('month','2026-03-15','sales,count'), 5);
SELECT t('sales total',                            rp('month','2026-03-15','sales,total'), 5300);
SELECT t('items sold',                             rp('month','2026-03-15','sales,units'), 8);
SELECT t('gross profit = 5300 - 1000',             rp('month','2026-03-15','profit,gross'), 4300);
SELECT t('zero-cost lines flagged',                rp('month','2026-03-15','profit,zero_cost_lines'), 1);
SELECT t('zero-cost revenue',                      rp('month','2026-03-15','profit,zero_cost_revenue'), 600);
\echo '    --- money received by method ---'
SELECT t('cash (voided sales excluded)',           rp('month','2026-03-15','money_in,cash'), 2500);
SELECT t('mpesa',                                  rp('month','2026-03-15','money_in,mpesa'), 900);
SELECT t('bank',                                   rp('month','2026-03-15','money_in,bank'), 200);
SELECT t('money in total',                         rp('month','2026-03-15','money_in,total'), 3600);
SELECT t('...of which new sales',                  rp('month','2026-03-15','money_in,new_sales'), 3200);
SELECT t('...of which debts collected',            rp('month','2026-03-15','money_in,debts_collected'), 400);
\echo '    --- debt roll-forward ---'
SELECT t('owed at start (S6 700 + S8 400)',        rp('month','2026-03-15','debt,owed_start'), 1100);
SELECT t('new credit given in March',              rp('month','2026-03-15','debt,new_credit'), 2600);
SELECT t('cleared in March (S6 400 + S8 50)',      rp('month','2026-03-15','debt,cleared'), 450);
SELECT t('voided during March (S8 350)',           rp('month','2026-03-15','debt,voided'), 350);
SELECT t('owed at end',                            rp('month','2026-03-15','debt,owed_end'), 2900);
SELECT t('debtors at end',                         rp('month','2026-03-15','debt,debtors_end'), 5);
SELECT t('identity: start + new - cleared - voided = end',
         rp('month','2026-03-15','debt,owed_start') + rp('month','2026-03-15','debt,new_credit')
         - rp('month','2026-03-15','debt,cleared') - rp('month','2026-03-15','debt,voided'),
         rp('month','2026-03-15','debt,owed_end'));
\echo '    --- bills and net savings ---'
SELECT t('bills accrued for March (Rent + WiFi)',  rp('month','2026-03-15','profit,bills_accrued'), 1200);
SELECT t('bills accrued: count',                   rp('month','2026-03-15','profit,bills_accrued_count'), 2);
SELECT t('bills paid in March (Rent + Feb Rent)',  rp('month','2026-03-15','profit,bills_paid_in_period'), 1500);
SELECT t('bills unpaid now',                       rp('month','2026-03-15','profit,bills_unpaid_now'), 200);
SELECT t('net savings = 4300 - 1200',              rp('month','2026-03-15','profit,net_savings'), 3100);
\echo '    --- stock ---'
SELECT t('opening units',                          rp('month','2026-03-15','stock,opening'), 36);
SELECT t('closing units = 36 + 2 - 9',             rp('month','2026-03-15','stock,closing'), 29);
SELECT t('closing matches fn_on_hand at the last instant',
         (SELECT COALESCE(SUM(fn_on_hand(p.id, '2026-03-31 23:59:59.999999+03')),0) FROM product p WHERE p.shop_id = :'sr'), 29);
SELECT t('sale movement: units out',
         (SELECT (e->>'out')::numeric FROM jsonb_array_elements(fn_report('month','2026-03-15')->'stock'->'movements') e WHERE e->>'reason' = 'sale'), 9);
SELECT t('void movement: units back in',
         (SELECT (e->>'in')::numeric FROM jsonb_array_elements(fn_report('month','2026-03-15')->'stock'->'movements') e WHERE e->>'reason' = 'sale_void'), 2);
SELECT t('sale lines with no stock movement (backfill S4)', rp('month','2026-03-15','stock,sale_lines_without_movement'), 1);
\echo '    --- rankings ---'
SELECT t('top item is Tee: units',                 rp('month','2026-03-15','top_items,0,units'), 5);
SELECT t('top item is Tee: revenue',               rp('month','2026-03-15','top_items,0,revenue'), 2600);
SELECT t('second item is Shirt: units',            rp('month','2026-03-15','top_items,1,units'), 3);
SELECT t('second item is Shirt: revenue',          rp('month','2026-03-15','top_items,1,revenue'), 2700);
SELECT t('Tee first by name',                      (rt('month','2026-03-15','top_items,0,name') = 'Tee')::int, 1);
SELECT t('categories merge Casual / casual  into one', jsonb_array_length(fn_report('month','2026-03-15')->'top_categories'), 1);
SELECT t('...with 8 units',                        rp('month','2026-03-15','top_categories,0,units'), 8);
SELECT t('...and 5300 revenue',                    rp('month','2026-03-15','top_categories,0,revenue'), 5300);
SELECT t('...tidied to "Casual"',                  (rt('month','2026-03-15','top_categories,0,category') = 'Casual')::int, 1);
SELECT t('owner made 3 sales for 2500',
         (SELECT (a->>'sales')::numeric * 1000 + (a->>'total')::numeric FROM jsonb_array_elements(fn_report('month','2026-03-15')->'attendants') a WHERE a->>'name' = 'R Owner'), 3 * 1000 + 2500);
SELECT t('attendant made 1 sale for 1000',
         (SELECT (a->>'sales')::numeric * 1000 + (a->>'total')::numeric FROM jsonb_array_elements(fn_report('month','2026-03-15')->'attendants') a WHERE a->>'name' = 'R Attendant'), 1 * 1000 + 1000);
SELECT t('deactivated attendant keeps their 1800, flagged inactive',
         (SELECT ((a->>'total')::numeric = 1800 AND a->>'active' = 'false')::int FROM jsonb_array_elements(fn_report('month','2026-03-15')->'attendants') a WHERE a->>'name' = 'R Former Att.'), 1);
\echo '    --- slow stock: no recent sales, oldest first, inactive products left out ---'
SELECT t('slow stock has 3 products (Ghost is inactive)', jsonb_array_length(fn_report('month','2026-03-15')->'slow_stock'), 3);
SELECT t('oldest is Old Coat, never sold',         (rt('month','2026-03-15','slow_stock,0,name') = 'Old Coat' AND rt('month','2026-03-15','slow_stock,0,never_sold') = 'true')::int, 1);
SELECT t('Old Coat quiet for 120 days',            rp('month','2026-03-15','slow_stock,0,days_quiet'), 120);
SELECT t('then Shirt (last sold 10 Mar): 21 days', (rt('month','2026-03-15','slow_stock,1,name') = 'Shirt')::int * rp('month','2026-03-15','slow_stock,1,days_quiet'), 21);
SELECT t('then Tee (last sold 25 Mar): 6 days',    (rt('month','2026-03-15','slow_stock,2,name') = 'Tee')::int * rp('month','2026-03-15','slow_stock,2,days_quiet'), 6);
\echo '    --- cash-outs and voids (information only) ---'
SELECT t('cash-outs count',                        rp('month','2026-03-15','cash_outs,count'), 4);
SELECT t('cash-outs total (April one excluded)',   rp('month','2026-03-15','cash_outs,total'), 2900);
SELECT t('supplier: 2 entries for 400',
         (SELECT ((e->>'count')::numeric = 2 AND (e->>'total')::numeric = 400)::int FROM jsonb_array_elements(fn_report('month','2026-03-15')->'cash_outs'->'by_reason') e WHERE e->>'reason' = 'supplier'), 1);
SELECT t('refund: 1 entry for 500',
         (SELECT ((e->>'count')::numeric = 1 AND (e->>'total')::numeric = 500)::int FROM jsonb_array_elements(fn_report('month','2026-03-15')->'cash_outs'->'by_reason') e WHERE e->>'reason' = 'refund'), 1);
SELECT t('voids in March (by voided_at)',          rp('month','2026-03-15','voids,count'), 2);
SELECT t('voids value',                            rp('month','2026-03-15','voids,value'), 1000);
SELECT t('cash-outs and voids do not reduce profit', rp('month','2026-03-15','profit,gross'), 4300);
\echo '    --- the daily series ---'
SELECT t('31 days in March',                       jsonb_array_length(fn_report('month','2026-03-15')->'daily'), 31);
SELECT t('1 March = 1000 (the 00:30 Nairobi sale)', rp('month','2026-03-15','daily,0,total'), 1000);
SELECT t('28 March = 0 (its sale was voided)',     rp('month','2026-03-15','daily,27,total'), 0);
SELECT t('daily totals add up to the month',       (SELECT SUM((e->>'total')::numeric) FROM jsonb_array_elements(fn_report('month','2026-03-15')->'daily') e), 5300);

\echo '    --- previous period and % change (February) ---'
SELECT t('previous: sales',                        rp('month','2026-03-15','previous,sales_total'), 900);
SELECT t('previous: orders',                       rp('month','2026-03-15','previous,orders'), 1);
SELECT t('previous: units',                        rp('month','2026-03-15','previous,units'), 1);
SELECT t('previous: gross profit',                 rp('month','2026-03-15','previous,gross_profit'), 700);
SELECT t('previous: money in',                     rp('month','2026-03-15','previous,money_in'), 200);
SELECT t('previous: bills',                        rp('month','2026-03-15','previous,bills'), 500);
SELECT t('previous: net savings',                  rp('month','2026-03-15','previous,net_savings'), 200);
SELECT t('change: sales +488.9%',                  rp('month','2026-03-15','change,sales_total'), 488.9);
SELECT t('change: orders +400.0%',                 rp('month','2026-03-15','change,orders'), 400.0);
SELECT t('change: units +700.0%',                  rp('month','2026-03-15','change,units'), 700.0);
SELECT t('change: gross profit +514.3%',           rp('month','2026-03-15','change,gross_profit'), 514.3);
SELECT t('change: money in +1700.0%',              rp('month','2026-03-15','change,money_in'), 1700.0);
SELECT t('change: net savings +1450.0%',           rp('month','2026-03-15','change,net_savings'), 1450.0);
SELECT t('previous period is February 2026',       (rt('month','2026-03-15','period,prev_from') = '2026-02-01' AND rt('month','2026-03-15','period,prev_to') = '2026-02-28')::int, 1);
SELECT t('a past month is not "partial"',          (fn_report('month','2026-03-15')->>'partial' = 'false')::int, 1);

\echo '    --- days, weeks, timezone edges ---'
SELECT t('1 March 00:30 Nairobi belongs to 1 March: count', rp('day','2026-03-01','sales,count'), 1);
SELECT t('...and total',                           rp('day','2026-03-01','sales,total'), 1000);
SELECT t('...and NOT to 28 Feb (UTC date)',        rp('day','2026-02-28','sales,count'), 0);
SELECT t('zero divisor: % change is JSON null',    (jsonb_typeof(fn_report('day','2026-03-05')->'change'->'sales_total') = 'null')::int, 1);
SELECT t('5 March sales',                          rp('day','2026-03-05','sales,total'), 1400);
SELECT t('week of Wed 4 Mar starts Monday 2 Mar',  (rt('week','2026-03-04','period,from') = '2026-03-02' AND rt('week','2026-03-04','period,to') = '2026-03-08')::int, 1);
SELECT t('Sunday 8 Mar is the same week',          (rt('week','2026-03-08','period,from') = '2026-03-02')::int, 1);
SELECT t('2-8 March: sales 1400',                  rp('week','2026-03-04','sales,total'), 1400);
SELECT t('2-8 March: money in 1500 (S2 1100 + S6 debt 400)', rp('week','2026-03-04','money_in,total'), 1500);
SELECT t('Sunday 1 Mar: week crosses the month start (from 23 Feb)', (rt('week','2026-03-01','period,from') = '2026-02-23' AND rt('week','2026-03-01','period,to') = '2026-03-01')::int, 1);
SELECT t('...and includes the 00:30 sale',         rp('week','2026-03-01','sales,total'), 1000);

\echo '    --- partial current period compares like with like ---'
RESET ROLE;
SELECT t('core: 1-20 Mar vs 1-20 Feb = +433.3%',
         (fn_report_core(:'sr', '2026-03-01','2026-03-20','2026-02-01','2026-02-20')->'change'->>'sales_total')::numeric, 433.3);
SELECT t('core: 1-20 Mar vs 1-19 Feb: nothing to compare -> null',
         (jsonb_typeof(fn_report_core(:'sr', '2026-03-01','2026-03-20','2026-02-01','2026-02-19')->'change'->'sales_total') = 'null')::int, 1);
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;
SELECT t('the current month is partial, prev_to = LEAST(prev_from + elapsed - 1, month end)',
         (fn_report('month', NULL)->>'partial' = 'true' OR extract(day FROM (now() AT TIME ZONE 'Africa/Nairobi')) = extract(day FROM (date_trunc('month', now() AT TIME ZONE 'Africa/Nairobi') + interval '1 month' - interval '1 day')))::int, 1);
SELECT t('...prev_to recomputed independently',
         (rt('month', NULL, 'period,prev_to') = to_char(
            LEAST(((date_trunc('month', (now() AT TIME ZONE 'Africa/Nairobi')) - interval '1 month')::date)
                  + ((now() AT TIME ZONE 'Africa/Nairobi')::date - date_trunc('month', now() AT TIME ZONE 'Africa/Nairobi')::date + 1) - 1,
                  date_trunc('month', now() AT TIME ZONE 'Africa/Nairobi')::date - 1), 'YYYY-MM-DD'))::int, 1);

\echo '    --- short months and leap years ---'
RESET ROLE;
SELECT t('February 2028 (leap) has 29 daily entries',
         jsonb_array_length(fn_report_core(:'sr', '2028-02-01','2028-02-29','2028-01-01','2028-01-29')->'daily'), 29);
SELECT t('February 2026 has 28 daily entries',
         jsonb_array_length(fn_report_core(:'sr', '2026-02-01','2026-02-28','2026-01-01','2026-01-28')->'daily'), 28);
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;
SELECT t('a 30-day month (April) has 30 entries',  jsonb_array_length(fn_report('month','2026-04-10')->'daily'), 30);
SELECT t('April: S9 counted, S10 excluded (voided)', rp('month','2026-04-10','sales,total'), 500);
SELECT t('April: S7''s late 200 payment is a debt cleared', rp('month','2026-04-10','money_in,debts_collected'), 200);
SELECT t('April: S10 voided 5 Apr shows as voided value', rp('month','2026-04-10','voids,count'), 1);
SELECT t('a month with no sales is zeros, not an error', rp('month','2025-11-10','sales,count'), 0);
SELECT t('...with every % change null',            (jsonb_typeof(fn_report('month','2025-11-10')->'change'->'sales_total') = 'null' AND jsonb_typeof(fn_report('month','2025-11-10')->'change'->'net_savings') = 'null')::int, 1);
SELECT t('...and a full daily series',             jsonb_array_length(fn_report('month','2025-11-10')->'daily'), 30);

\echo '    --- privacy: no phone numbers, no logo bytes ---'
SELECT t('report never contains the customer phone', (fn_report('month','2026-03-15')::text NOT LIKE '%254799999999%')::int, 1);
SELECT t('...nor a customer_phone key',            (fn_report('month','2026-03-15')::text NOT LIKE '%customer_phone%')::int, 1);
SELECT t('has_logo is a plain boolean',            (jsonb_typeof(fn_report('month','2026-03-15')->'shop'->'has_logo') = 'boolean')::int, 1);
SELECT t('...and no image data is included',       (NOT (fn_report('month','2026-03-15')->'shop' ? 'data'))::int, 1);
SELECT t('shop name is shown',                     (rt('month','2026-03-15','shop,name') = 'Report Test Shop R')::int, 1);

\echo '    --- paid granularities are locked (17_report_paywall.sql), unknown ones refused, and the future ---'
SELECT t('an unpaid quarter comes back locked, not as figures', (fn_report('quarter','2026-03-15')->>'locked' = 'true' AND NOT (fn_report('quarter','2026-03-15') ? 'sales'))::int, 1);
SELECT t('an unpaid year comes back locked, not as figures',    (fn_report('year','2026-03-15')->>'locked' = 'true' AND NOT (fn_report('year','2026-03-15') ? 'sales'))::int, 1);
DO $$ BEGIN
  PERFORM fn_report('decade', '2026-03-15');
  RAISE NOTICE 'FAIL  an unknown granularity accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  an unknown granularity is refused'; END $$;
DO $$ BEGIN
  PERFORM fn_report(NULL, '2026-03-15');
  RAISE NOTICE 'FAIL  null granularity accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a missing granularity is refused'; END $$;
DO $$ BEGIN
  PERFORM fn_report('day', '2100-01-01');
  RAISE NOTICE 'FAIL  a future date accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a future date is refused'; END $$;

\echo ''
\echo '=== reports: shop V (second shop) ==='
RESET ROLE;
SELECT set_config('app.staff_id', :'vo', true);
SET LOCAL ROLE gt_owner;
SELECT t('V sales total',                          rp('month','2026-03-15','sales,total'), 1100);
SELECT t('V orders',                               rp('month','2026-03-15','sales,count'), 2);
SELECT t('V gross profit',                         rp('month','2026-03-15','profit,gross'), 800);
SELECT t('V money in (voided sale''s cash excluded)', rp('month','2026-03-15','money_in,total'), 900);
SELECT t('V bills',                                rp('month','2026-03-15','profit,bills_accrued'), 250);
SELECT t('V net savings',                          rp('month','2026-03-15','profit,net_savings'), 550);
SELECT t('V matches v_month_pnl: sales',           rp('month','2026-03-15','sales,total') - (SELECT sales FROM v_month_pnl WHERE period = '2026-03-01'), 0);
SELECT t('V matches v_month_pnl: orders',          rp('month','2026-03-15','sales,count') - (SELECT orders FROM v_month_pnl WHERE period = '2026-03-01'), 0);
SELECT t('V matches v_month_pnl: gross profit',    rp('month','2026-03-15','profit,gross') - (SELECT gross_profit FROM v_month_pnl WHERE period = '2026-03-01'), 0);
SELECT t('V matches v_month_pnl: collected',       rp('month','2026-03-15','money_in,total') - (SELECT cash_collected FROM v_month_pnl WHERE period = '2026-03-01'), 0);
SELECT t('V matches v_month_pnl: bills',           rp('month','2026-03-15','profit,bills_accrued') - (SELECT bills FROM v_month_pnl WHERE period = '2026-03-01'), 0);
SELECT t('V matches v_month_pnl: net after bills', rp('month','2026-03-15','profit,net_savings') - (SELECT net_after_bills FROM v_month_pnl WHERE period = '2026-03-01'), 0);
SELECT t('V report contains none of R''s figures', (fn_report('month','2026-03-15')::text NOT LIKE '%5300%' AND fn_report('month','2026-03-15')::text NOT LIKE '%Report Test Shop R%' AND fn_report('month','2026-03-15')::text NOT LIKE '%R Owner%')::int, 1);
SELECT t('V has no slow stock from R (only VTee)', jsonb_array_length(fn_report('month','2026-03-15')->'slow_stock'), 1);
SELECT t('V sees only its own staff in attendants', jsonb_array_length(fn_report('month','2026-03-15')->'attendants'), 1);

\echo ''
\echo '=== reports: shop R is unchanged by shop V ==='
RESET ROLE;
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;
SELECT t('R total still 5300',                     rp('month','2026-03-15','sales,total'), 5300);
SELECT t('R stock closing still 29',               rp('month','2026-03-15','stock,closing'), 29);

\echo ''
\echo '=== reports: who may call what ==='
RESET ROLE;
SELECT set_config('app.staff_id', :'ra', true);
SET LOCAL ROLE gt_attendant;
DO $$ BEGIN
  PERFORM fn_report('month', '2026-03-15');
  RAISE NOTICE 'FAIL  attendant ran fn_report';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  an attendant cannot run fn_report'; END $$;
RESET ROLE;
SELECT t('as the DB owner with an attendant session: NULL',  (fn_report('month','2026-03-15') IS NULL)::int, 1);
SELECT set_config('app.staff_id', :'rb', true);
SELECT t('a deactivated staff session gets NULL',            (fn_report('month','2026-03-15') IS NULL)::int, 1);
SELECT set_config('app.staff_id', '', true);
SELECT t('no session gets NULL',                             (fn_report('month','2026-03-15') IS NULL)::int, 1);
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;
DO $$ BEGIN
  PERFORM fn_report_core(current_shop(), '2026-03-01','2026-03-31','2026-02-01','2026-02-28');
  RAISE NOTICE 'FAIL  owner called fn_report_core directly';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  even the owner cannot call fn_report_core (only the gate can)'; END $$;
DO $$ BEGIN
  PERFORM fn_report_head(current_shop(), now(), now(), current_date, current_date);
  RAISE NOTICE 'FAIL  owner called fn_report_head directly';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  fn_report_head is not callable'; END $$;
DO $$ BEGIN
  PERFORM fn_report_pct(1, 2);
  RAISE NOTICE 'FAIL  owner called fn_report_pct directly';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  fn_report_pct is not callable'; END $$;
DO $$ BEGIN
  PERFORM fn_shop_has_logo(current_shop());
  RAISE NOTICE 'FAIL  owner called fn_shop_has_logo directly';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  fn_shop_has_logo is not callable'; END $$;
RESET ROLE;

\echo ''
\echo '=== reports: attendants can no longer read sale cost ==='
SELECT id AS teeid FROM product WHERE name = 'Tee' AND shop_id = :'sr' \gset
SELECT set_config('app.staff_id', :'ra', true);
SET LOCAL ROLE gt_attendant;
DO $$ BEGIN
  PERFORM unit_cost FROM sale_line;
  RAISE NOTICE 'FAIL  attendant read sale_line.unit_cost';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot read sale_line.unit_cost'; END $$;
DO $$ BEGIN
  PERFORM 1 FROM sale_line;
  RAISE NOTICE 'FAIL  attendant read sale_line at all';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot read sale_line at all'; END $$;
SELECT t('the attendant catalogue still works',    (SELECT (count(*) > 0)::int FROM v_catalogue_public), 1);
SELECT t('recording a sale as an attendant still works',
         (sp_record_sale(gen_random_uuid(), :'ra',
            jsonb_build_array(jsonb_build_object('product_id', :'teeid'::uuid, 'qty', 1, 'unit_price', 500)),
            '[]'::jsonb) IS NOT NULL)::int, 1);
RESET ROLE;

DROP FUNCTION rp(text, date, text);
DROP FUNCTION rt(text, date, text);

ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);

-- ============================================================================
-- GentsThriftKe — acceptance tests
--   psql -d gentsthrift -f 99_test.sql
--
-- Runs inside a transaction and rolls back, so it is safe to run against a
-- seeded database as often as you like.  Every line must read PASS.
-- ============================================================================
\set ON_ERROR_STOP on
\pset pager off
\pset tuples_only on
\pset format unaligned

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got = want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 48) || 'got ' || COALESCE(got::text,'null')
      || '  want ' || COALESCE(want::text,'null');
$$;

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;

\echo ''
\echo '=== figures reconciled against the workbook ========================='
SELECT t('Aug sales',            (SELECT sales           FROM v_month_pnl WHERE period='2026-08-01'), 19800);
SELECT t('Aug cost of goods',    (SELECT cost_of_goods   FROM v_month_pnl WHERE period='2026-08-01'), 11900);
SELECT t('Aug gross profit',     (SELECT gross_profit    FROM v_month_pnl WHERE period='2026-08-01'),  7900);
SELECT t('Aug orders, not 14 lines',(SELECT orders       FROM v_month_pnl WHERE period='2026-08-01'),    12);
SELECT t('Aug bills',            (SELECT bills           FROM v_month_pnl WHERE period='2026-08-01'), 57100);
SELECT t('Aug net after bills',  (SELECT net_after_bills FROM v_month_pnl WHERE period='2026-08-01'),-49200);
SELECT t('Sep bills now visible',(SELECT bills           FROM v_month_pnl WHERE period='2026-09-01'), 57100);
SELECT t('Sep bills unpaid',     (SELECT bills_unpaid    FROM v_month_pnl WHERE period='2026-09-01'), 56500);
-- 220,600 rather than the workbook's 215,600: see the note on socks in 04_seed.sql.
SELECT t('Aug stock spend',      (SELECT stock_spend     FROM v_month_pnl WHERE period='2026-08-01'),220600);

\echo ''
\echo '=== the KES 7,800 phantom debt ====================================='
SELECT t('True outstanding debt', (SELECT COALESCE(SUM(balance),0) FROM v_debtors), 0);
SELECT t('Martin is one order of three lines',
         (SELECT COUNT(*) FROM sale_line sl JOIN sale s ON s.id=sl.sale_id
          WHERE s.customer_name='Martin'), 3);
SELECT t('Martin owes nothing',
         (SELECT balance FROM v_sale_totals v JOIN sale s ON s.id=v.sale_id
          WHERE s.customer_name='Martin'), 0);

\echo ''
\echo '=== stock ledger ==================================================='
SELECT t('Trousers on hand',      (SELECT on_hand        FROM v_stock_on_hand WHERE name='Official Trousers'), 137);
SELECT t('Trousers received',     (SELECT total_received FROM v_stock_on_hand WHERE name='Official Trousers'), 150);
SELECT t('Trousers sold',         (SELECT total_sold     FROM v_stock_on_hand WHERE name='Official Trousers'),  13);
SELECT t('Official Shirts on hand',(SELECT on_hand       FROM v_stock_on_hand WHERE name='Official Shirts'),    56);
SELECT t('Socks on hand',         (SELECT on_hand        FROM v_stock_on_hand WHERE name='Socks'),              96);
SELECT t('Avg cost trousers',     (SELECT avg_cost       FROM v_stock_on_hand WHERE name='Official Trousers'), 600);
SELECT t('Stock at cost',         (SELECT SUM(stock_value_cost)   FROM v_stock_on_hand), 208700);
SELECT t('Stock at retail',       (SELECT SUM(stock_value_retail) FROM v_stock_on_hand), 378600);

\echo ''
\echo '=== capital stuck in slow lines ===================================='
SELECT 'INFO  ' || COUNT(*) || ' lines would take over 90 days to clear, holding KES '
       || ROUND(SUM(stock_value_cost))
FROM v_product_velocity
WHERE on_hand > 0 AND (days_of_cover IS NULL OR days_of_cover > 90);

\echo ''
\echo '=== guards ========================================================='

DO $$ BEGIN
  PERFORM sp_record_sale('deadbeef-0000-4000-8000-000000000001'::uuid,
    '11111111-1111-1111-1111-111111111111',
    '[{"product_id":"a0000009-0000-4000-8000-000000000009","qty":99,"unit_price":2000}]',
    '[]','Chancer');
  RAISE NOTICE 'FAIL  oversell was allowed';
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'PASS  oversell blocked (%)', SQLERRM;
END $$;

DO $$ DECLARE n int; BEGIN
  PERFORM sp_record_sale('5a1e0001-0000-4000-8000-000000000001'::uuid,
    '11111111-1111-1111-1111-111111111111',
    '[{"product_id":"a0000001-0000-4000-8000-000000000001","qty":2,"unit_price":900}]',
    '[]','Henry');
  SELECT COUNT(*) INTO n FROM sale WHERE client_uuid='5a1e0001-0000-4000-8000-000000000001';
  RAISE NOTICE '%  a replayed sync batch creates no duplicate', CASE WHEN n=1 THEN 'PASS' ELSE 'FAIL' END;
END $$;

DO $$ BEGIN
  DELETE FROM sale_line WHERE id = (SELECT MIN(id) FROM sale_line);
  RAISE NOTICE 'FAIL  sale history was deletable';
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'PASS  sale history is append-only';
END $$;

DO $$ BEGIN
  INSERT INTO stock_movement (product_id, qty_delta, reason, staff_id)
  VALUES ('a000000c-0000-4000-8000-00000000000c', -99, 'write_off',
          '11111111-1111-1111-1111-111111111111');
  RAISE NOTICE 'FAIL  stock was driven negative';
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'PASS  stock cannot go negative by any route';
END $$;

DO $$
DECLARE v_sale uuid; v_before int; v_after int; v_sales numeric; v_coll_before numeric; v_coll numeric;
BEGIN
  SELECT id INTO v_sale FROM sale WHERE customer_name='JK';
  SELECT cash_collected INTO v_coll_before FROM v_month_pnl WHERE period='2026-08-01';
  v_before := fn_on_hand('a0000009-0000-4000-8000-000000000009');
  PERFORM sp_void_sale(v_sale,'11111111-1111-1111-1111-111111111111','customer returned it');
  v_after := fn_on_hand('a0000009-0000-4000-8000-000000000009');
  RAISE NOTICE '%  a void puts the piece back on the shelf (% to %)',
    CASE WHEN v_after = v_before+1 THEN 'PASS' ELSE 'FAIL' END, v_before, v_after;
  SELECT sales INTO v_sales FROM v_month_pnl WHERE period='2026-08-01';
  RAISE NOTICE '%  the voided sale leaves the month total (now %)',
    CASE WHEN v_sales = 17800 THEN 'PASS' ELSE 'FAIL' END, v_sales;
  SELECT cash_collected INTO v_coll FROM v_month_pnl WHERE period='2026-08-01';
  RAISE NOTICE '%  the voided sale''s payment leaves cash collected (% to %)',
    CASE WHEN v_coll = v_coll_before - 2000 THEN 'PASS' ELSE 'FAIL' END, v_coll_before, v_coll;
  DECLARE v_shift uuid; v_cash numeric; v_orders bigint;
  BEGIN
    INSERT INTO shift (staff_id, opening_float, closed_at, counted_cash)
    VALUES ('11111111-1111-1111-1111-111111111111', 0, now(), 0) RETURNING id INTO v_shift;
    INSERT INTO payment (sale_id, client_uuid, method, amount, staff_id, shift_id)
    VALUES (v_sale, gen_random_uuid(), 'cash', 500, '11111111-1111-1111-1111-111111111111', v_shift);
    SELECT cash_taken, orders INTO v_cash, v_orders FROM v_shift_reconciliation WHERE shift_id = v_shift;
    RAISE NOTICE '%  cash on a voided sale is not counted in the shift (cash % orders %)',
      CASE WHEN v_cash = 0 AND v_orders = 0 THEN 'PASS' ELSE 'FAIL' END, v_cash, v_orders;
  END;
  BEGIN
    PERFORM sp_void_sale(v_sale,'11111111-1111-1111-1111-111111111111','again');
    RAISE NOTICE 'FAIL  the same sale was voided twice';
  EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS  a sale cannot be voided twice';
  END;
END $$;

DO $$ DECLARE n int; BEGIN
  PERFORM set_config('app.staff_id','11111111-1111-1111-1111-111111111111',true);
  UPDATE product SET sell_price = 1050 WHERE name='Official Trousers';
  SELECT COUNT(*) INTO n FROM price_change
   WHERE product_id='a0000001-0000-4000-8000-000000000001' AND new_price=1050;
  RAISE NOTICE '%  every price change is logged with who did it',
    CASE WHEN n=1 THEN 'PASS' ELSE 'FAIL' END;
END $$;

DO $$ DECLARE v_before numeric; v_after numeric; BEGIN
  SELECT gross_profit INTO v_before FROM v_month_pnl WHERE period='2026-08-01';
  PERFORM sp_receive_stock('cafe0001-0000-4000-8000-000000000001'::uuid,
    'a0000001-0000-4000-8000-000000000001', 50, 850,
    '11111111-1111-1111-1111-111111111111', now(), 'supplier raised the price');
  SELECT gross_profit INTO v_after FROM v_month_pnl WHERE period='2026-08-01';
  RAISE NOTICE '%  a costlier delivery today does not rewrite August profit',
    CASE WHEN v_before = v_after THEN 'PASS' ELSE 'FAIL' END;
  RAISE NOTICE '%  but it does move the average cost for future sales',
    CASE WHEN fn_avg_cost('a0000001-0000-4000-8000-000000000001') > 600 THEN 'PASS' ELSE 'FAIL' END;
END $$;

\echo ''
\echo '=== the attendant boundary ========================================='
\echo '    (app.staff_id set to the attendant, exactly as the API does it)'

SET LOCAL app.staff_id = '22222222-2222-2222-2222-222222222222';
SET LOCAL ROLE gt_attendant;

DO $$ BEGIN
  RAISE NOTICE '%  session identity is the attendant',
    CASE WHEN current_staff() = '22222222-2222-2222-2222-222222222222' THEN 'PASS' ELSE 'FAIL' END;
END $$;

DO $$ BEGIN PERFORM avg_cost FROM v_stock_on_hand LIMIT 1;
  RAISE NOTICE 'FAIL  attendant read cost prices';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  attendant cannot read cost prices'; END $$;

DO $$ BEGIN PERFORM unit_cost FROM stock_movement LIMIT 1;
  RAISE NOTICE 'FAIL  attendant read unit_cost off the ledger';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  attendant cannot read unit_cost off the ledger'; END $$;

DO $$ BEGIN PERFORM * FROM v_month_pnl LIMIT 1;
  RAISE NOTICE 'FAIL  attendant read the P&L';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  attendant cannot read the P&L'; END $$;

DO $$ BEGIN PERFORM * FROM bill LIMIT 1;
  RAISE NOTICE 'FAIL  attendant read the bills';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  attendant cannot read the bills'; END $$;

DO $$ BEGIN UPDATE product SET sell_price = 100 WHERE name='College Jackets';
  RAISE NOTICE 'FAIL  attendant discounted a 2,000 jacket to 100';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  attendant cannot change a price'; END $$;

DO $$ BEGIN PERFORM sp_void_sale((SELECT id FROM sale LIMIT 1),
    '22222222-2222-2222-2222-222222222222','oops');
  RAISE NOTICE 'FAIL  attendant voided a sale';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  attendant cannot void a sale'; END $$;

DO $$ BEGIN
  INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id)
  VALUES ('a0000001-0000-4000-8000-000000000001', 20, 600, 'delivery',
          '22222222-2222-2222-2222-222222222222');
  RAISE NOTICE 'FAIL  attendant invented a delivery';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  attendant cannot invent stock arriving'; END $$;

DO $$ BEGIN
  INSERT INTO sale (client_uuid, staff_id, customer_name)
  VALUES (gen_random_uuid(), '11111111-1111-1111-1111-111111111111', 'posted as the owner');
  RAISE NOTICE 'FAIL  attendant posted a sale under the owner name';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  attendant cannot post under another name'; END $$;

DO $$ DECLARE n int; BEGIN
  SELECT COUNT(*) INTO n FROM sale;
  RAISE NOTICE '%  attendant sees none of the back history (% rows)',
    CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, n;
END $$;

\echo '    --- and what the attendant CAN do ---'

DO $$ DECLARE n int; BEGIN
  SELECT COUNT(*) INTO n FROM v_catalogue_public;
  RAISE NOTICE '%  attendant sees the whole catalogue to sell from (%)',
    CASE WHEN n = 12 THEN 'PASS' ELSE 'FAIL' END, n;
END $$;

DO $$ DECLARE v uuid; BEGIN
  INSERT INTO shift (staff_id, opening_float)
  VALUES ('22222222-2222-2222-2222-222222222222', 500);
  RAISE NOTICE 'PASS  attendant can open a shift with a counted float';
  SELECT sp_record_sale(gen_random_uuid(),'22222222-2222-2222-2222-222222222222',
    '[{"product_id":"a000000b-0000-4000-8000-00000000000b","qty":2,"unit_price":100}]',
    format('[{"client_uuid":"%s","method":"cash","amount":200}]', gen_random_uuid())::jsonb,
    'Walk-in') INTO v;
  RAISE NOTICE '%  attendant can record a sale', CASE WHEN v IS NOT NULL THEN 'PASS' ELSE 'FAIL' END;
END $$;

DO $$ DECLARE n int; BEGIN
  SELECT COUNT(*) INTO n FROM sale;
  RAISE NOTICE '%  and afterwards sees their own sale for today (%)',
    CASE WHEN n = 1 THEN 'PASS' ELSE 'FAIL' END, n;
END $$;

RESET ROLE;

\echo ''
\echo '=== the evening count =============================================='
DO $$ DECLARE v_exp numeric; v_var numeric; BEGIN
  UPDATE shift SET closed_at = now(), counted_cash = 600, close_note = 'evening count'
   WHERE closed_at IS NULL;
  SELECT expected_cash, variance INTO v_exp, v_var
    FROM v_shift_reconciliation WHERE closed_at IS NOT NULL LIMIT 1;
  RAISE NOTICE '%  expected cash = float 500 + cash taken 200 = %',
    CASE WHEN v_exp = 700 THEN 'PASS' ELSE 'FAIL' END, v_exp;
  RAISE NOTICE '%  counting 600 flags the drawer % short',
    CASE WHEN v_var = -100 THEN 'PASS' ELSE 'FAIL' END, ABS(v_var);
END $$;

\echo ''
\echo '=== audit trail ===================================================='
SELECT t('Audited sale writes match sale rows',
         (SELECT COUNT(*) FROM audit_log WHERE table_name='sale' AND action='INSERT')::numeric,
         (SELECT COUNT(*) FROM sale)::numeric);

\echo ''
\echo '=== day summary (Nairobi calendar day) ============================='
\echo '    shop X float 2000; shop Y float 500; all fixtures in March 2026'

RESET ROLE;
\set sx 'd0000001-0000-4000-8000-000000000001'
\set sy 'd0000002-0000-4000-8000-000000000002'
\set xo 'd1000001-0000-4000-8000-000000000001'
\set xa 'd1000002-0000-4000-8000-000000000002'
\set yo 'd1000003-0000-4000-8000-000000000003'

INSERT INTO shop (id, name, default_float) VALUES
  (:'sx', 'Day Test Shop X', 2000),
  (:'sy', 'Day Test Shop Y',  500);

INSERT INTO staff (id, name, phone, role, pin_hash, shop_id) VALUES
  (:'xo', 'X Owner',     '254711000001', 'owner',     crypt('1234', gen_salt('bf')), :'sx'),
  (:'xa', 'X Attendant', '254711000002', 'attendant', crypt('5678', gen_salt('bf')), :'sx'),
  (:'yo', 'Y Owner',     '254711000003', 'owner',     crypt('1234', gen_salt('bf')), :'sy');

INSERT INTO product (name, category, sell_price, shop_id) VALUES
  ('Cardigans','Casual',1500,:'sx'), ('Normal Sweater','Official',1000,:'sx'),
  ('College Jackets','Casual',2000,:'sx'), ('Official Shirts','Shirts',1000,:'sx'),
  ('Flannels','Casual',900,:'sx'), ('Socks','Official',100,:'sx'),
  ('Normal Jeans','Casual',1700,:'sx'), ('Suit','Official',5000,:'sy');

-- Complete sales. Times are Nairobi (+03).
--   dt-N 23:30+03 on 10 Mar = 20:30 UTC on 10 Mar: belongs to 10 Mar.
--   dt-M 00:30+03 on 11 Mar = 21:30 UTC on 10 Mar: a UTC-date grouping would
--        wrongly put it on 10 Mar. dt-M0 is exactly midnight Nairobi: 11 Mar.
INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note) VALUES
  (gen_random_uuid(), :'xo', :'sx', '2026-03-10 09:00+03', 'dt-A'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-10 11:00+03', 'dt-B'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-10 14:00+03', 'dt-C'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-10 12:00+03', 'dt-S'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-10 15:00+03', 'dt-Z'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-10 23:30+03', 'dt-N'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-11 00:30+03', 'dt-M'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-11 00:00+03', 'dt-M0'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-03 10:00+03', 'dt-OLD'),
  (gen_random_uuid(), :'yo', :'sy', '2026-03-10 09:00+03', 'dt-Y1');
-- Voided sales. V1 sold and voided on 10 Mar. V2 sold 3 Mar, voided 10 Mar.
INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note,
                  status, voided_by, voided_at, void_reason) VALUES
  (gen_random_uuid(), :'xo', :'sx', '2026-03-10 13:00+03', 'dt-V1',
   'void', :'xo', '2026-03-10 17:00+03', 'test'),
  (gen_random_uuid(), :'xo', :'sx', '2026-03-03 11:00+03', 'dt-V2',
   'void', :'xo', '2026-03-10 18:00+03', 'test');

INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
SELECT s.id, p.id, v.qty, v.price, v.cost
  FROM (VALUES
    ('dt-A','Cardigans',1,1500,900),
    ('dt-B','Normal Sweater',2,1000,500),
    ('dt-C','College Jackets',1,2000,1000), ('dt-C','Official Shirts',1,1000,400),
    ('dt-S','Flannels',1,1200,400),
    ('dt-Z','Socks',4,200,50),
    ('dt-N','Socks',3,100,50),
    ('dt-M','Normal Jeans',1,400,200),
    ('dt-M0','Normal Jeans',1,250,100),
    ('dt-OLD','Normal Jeans',1,1200,600),
    ('dt-V1','Cardigans',1,900,500),
    ('dt-V2','Normal Sweater',1,600,300),
    ('dt-Y1','Suit',1,5000,3000)) v(note, pname, qty, price, cost)
  JOIN sale s    ON s.note = v.note AND s.shop_id IN (:'sx', :'sy')
  JOIN product p ON p.name = v.pname AND p.shop_id = s.shop_id;

-- Payments. dt-C is 1000 cash + 2000 credit. dt-Z has NO payment (zero-deposit
-- credit). dt-S is a split payment (700 cash + 500 bank). dt-OLD (3 Mar) gets a
-- 500 cash and a 300 M-Pesa debt payment on 10 Mar. dt-V1 and dt-V2 are voided
-- sales that still carry payments.
INSERT INTO payment (sale_id, client_uuid, method, amount, received_at, staff_id, shop_id)
SELECT s.id, gen_random_uuid(), v.method::pay_method, v.amount, v.paid_at::timestamptz,
       s.staff_id, s.shop_id
  FROM (VALUES
    ('dt-A','cash',1500,'2026-03-10 09:00+03'),
    ('dt-B','mpesa',2000,'2026-03-10 11:00+03'),
    ('dt-C','cash',1000,'2026-03-10 14:00+03'),
    ('dt-S','cash',700,'2026-03-10 12:00+03'),
    ('dt-S','bank',500,'2026-03-10 12:00+03'),
    ('dt-N','cash',300,'2026-03-10 23:30+03'),
    ('dt-OLD','cash',200,'2026-03-03 10:00+03'),
    ('dt-OLD','cash',500,'2026-03-10 16:00+03'),
    ('dt-OLD','mpesa',300,'2026-03-10 16:30+03'),
    ('dt-V1','cash',900,'2026-03-10 13:00+03'),
    ('dt-V2','cash',400,'2026-03-10 10:00+03'),
    ('dt-M','cash',400,'2026-03-11 00:30+03'),
    ('dt-M0','cash',250,'2026-03-11 00:00+03'),
    ('dt-Y1','cash',5000,'2026-03-10 09:00+03')) v(note, method, amount, paid_at)
  JOIN sale s ON s.note = v.note AND s.shop_id IN (:'sx', :'sy');

CREATE FUNCTION dsum(d date, path text) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT (fn_day_summary(d) #>> string_to_array(path, ','))::numeric $$;
CREATE FUNCTION dtxt(d date, path text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT fn_day_summary(d) #>> string_to_array(path, ',') $$;

\echo '    --- shop X owner, through the real role and RLS ---'
SELECT set_config('app.staff_id', :'xo', true);
SET LOCAL ROLE gt_owner;

-- Tuesday 10 Mar
SELECT t('D sales count (V1 void, M/M0/OLD excluded)', dsum('2026-03-10','sales,count'), 6);
SELECT t('D sales total (split sale not doubled)',      dsum('2026-03-10','sales,total'), 8800);
SELECT t('D new sales cash',    dsum('2026-03-10','money_in,new_sales,cash'),  3500);
SELECT t('D new sales mpesa',   dsum('2026-03-10','money_in,new_sales,mpesa'), 2000);
SELECT t('D new sales bank',    dsum('2026-03-10','money_in,new_sales,bank'),   500);
SELECT t('D new sales total',   dsum('2026-03-10','money_in,new_sales,total'), 6000);
SELECT t('D debts cash',        dsum('2026-03-10','money_in,debts_collected,cash'),  500);
SELECT t('D debts mpesa',       dsum('2026-03-10','money_in,debts_collected,mpesa'), 300);
SELECT t('D debts bank',        dsum('2026-03-10','money_in,debts_collected,bank'),    0);
SELECT t('D debts total',       dsum('2026-03-10','money_in,debts_collected,total'), 800);
SELECT t('D all cash (no voided-sale cash)', dsum('2026-03-10','money_in,all,cash'),  4000);
SELECT t('D all mpesa',         dsum('2026-03-10','money_in,all,mpesa'), 2300);
SELECT t('D all bank',          dsum('2026-03-10','money_in,all,bank'),   500);
SELECT t('D all total',         dsum('2026-03-10','money_in,all,total'), 6800);
SELECT t('D credit owed count (C and zero-deposit Z)', dsum('2026-03-10','credit_owed,count'), 2);
SELECT t('D credit owed amount', dsum('2026-03-10','credit_owed,amount'), 2800);
SELECT t('D sales - new-sale money = credit owed',
         dsum('2026-03-10','sales,total') - dsum('2026-03-10','money_in,new_sales,total'),
         dsum('2026-03-10','credit_owed,amount'));
SELECT t('D items units',       dsum('2026-03-10','items,units'), 13);
SELECT t('D top list capped at 5', jsonb_array_length(fn_day_summary('2026-03-10')->'items'->'top'), 5);
SELECT t('D top seller is Socks',  CASE WHEN dtxt('2026-03-10','items,top,0,name') = 'Socks' THEN 1 ELSE 0 END, 1);
SELECT t('D top seller units',     dsum('2026-03-10','items,top,0,units'), 7);
SELECT t('D second is Normal Sweater', CASE WHEN dtxt('2026-03-10','items,top,1,name') = 'Normal Sweater' THEN 1 ELSE 0 END, 1);
SELECT t('D Cardigans 1 (voided one not counted)', dsum('2026-03-10','items,top,2,units'), 1);
SELECT t('D voids count (by voided_at)', dsum('2026-03-10','voids,count'), 2);
SELECT t('D voids value',        dsum('2026-03-10','voids,value'), 1500);
SELECT t('D opening float',      dsum('2026-03-10','cash,opening_float'), 2000);
SELECT t('D cash in',            dsum('2026-03-10','cash,cash_in'), 4000);
SELECT t('D expected cash = 2000 + 4000 + 1300 voided cash', dsum('2026-03-10','cash,expected'), 7300);

-- Timezone boundary: Wed 11 Mar
SELECT t('11 Mar sales count (00:30 and 00:00 Nairobi)', dsum('2026-03-11','sales,count'), 2);
SELECT t('11 Mar sales total',   dsum('2026-03-11','sales,total'), 650);
SELECT t('11 Mar cash',          dsum('2026-03-11','money_in,all,cash'), 650);
SELECT t('11 Mar expected cash', dsum('2026-03-11','cash,expected'), 2650);
SELECT t('11 Mar credit owed',   dsum('2026-03-11','credit_owed,amount'), 0);
SELECT t('11 Mar voids',         dsum('2026-03-11','voids,count'), 0);

-- Older day: credit owed reflects debt payments made later; V2's void is on 10 Mar
SELECT t('3 Mar sales count (void V2 excluded)', dsum('2026-03-03','sales,count'), 1);
SELECT t('3 Mar sales total',    dsum('2026-03-03','sales,total'), 1200);
SELECT t('3 Mar new-sale cash',  dsum('2026-03-03','money_in,new_sales,cash'), 200);
SELECT t('3 Mar credit owed now (1200-200-500-300)', dsum('2026-03-03','credit_owed,amount'), 200);
SELECT t('3 Mar voids (V2 voided on 10 Mar)', dsum('2026-03-03','voids,count'), 0);
SELECT t('3 Mar expected cash',  dsum('2026-03-03','cash,expected'), 2200);

-- Sunday 15 Mar: nothing recorded, zeros not nulls, no error
SELECT t('Sunday sales count',   dsum('2026-03-15','sales,count'), 0);
SELECT t('Sunday sales total',   dsum('2026-03-15','sales,total'), 0);
SELECT t('Sunday money in',      dsum('2026-03-15','money_in,all,total'), 0);
SELECT t('Sunday items units',   dsum('2026-03-15','items,units'), 0);
SELECT t('Sunday voids',         dsum('2026-03-15','voids,count'), 0);
SELECT t('Sunday expected = float only', dsum('2026-03-15','cash,expected'), 2000);
SELECT t('Sunday top is [] not null',
         CASE WHEN fn_day_summary('2026-03-15')->'items'->'top' = '[]'::jsonb THEN 1 ELSE 0 END, 1);

-- Default date = today in Nairobi
SELECT t('NULL date means Nairobi today',
         CASE WHEN fn_day_summary(NULL)->>'date'
                 = to_char(now() AT TIME ZONE 'Africa/Nairobi', 'YYYY-MM-DD') THEN 1 ELSE 0 END, 1);

\echo '    --- shop Y owner cannot see shop X ---'
SELECT set_config('app.staff_id', :'yo', true);
SELECT t('Y sales count 10 Mar',    dsum('2026-03-10','sales,count'), 1);
SELECT t('Y sales total 10 Mar',    dsum('2026-03-10','sales,total'), 5000);
SELECT t('Y cash 10 Mar',           dsum('2026-03-10','money_in,all,cash'), 5000);
SELECT t('Y expected = 500 + 5000', dsum('2026-03-10','cash,expected'), 5500);
SELECT t('Y sees none of X on 3 Mar', dsum('2026-03-03','sales,count'), 0);
SELECT t('Y sees none of X voids',   dsum('2026-03-10','voids,count'), 0);

\echo '    --- the attendant gets nothing ---'
SELECT set_config('app.staff_id', :'xa', true);
SET LOCAL ROLE gt_attendant;
DO $$ BEGIN PERFORM fn_day_summary('2026-03-10');
  RAISE NOTICE 'FAIL  attendant read the day summary';
EXCEPTION WHEN insufficient_privilege THEN
  RAISE NOTICE 'PASS  attendant cannot run the day summary (permission denied)';
END $$;

RESET ROLE;
-- Even if a grant were ever widened by mistake: a non-owner, or no session, gets NULL.
SELECT set_config('app.staff_id', :'xa', true);
SELECT t('attendant session gets NULL from the function',
         CASE WHEN fn_day_summary('2026-03-10') IS NULL THEN 1 ELSE 0 END, 1);
SELECT set_config('app.staff_id', '', true);
SELECT t('no session gets NULL from the function',
         CASE WHEN fn_day_summary('2026-03-10') IS NULL THEN 1 ELSE 0 END, 1);

DROP FUNCTION dsum(date, text);
DROP FUNCTION dtxt(date, text);


ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);

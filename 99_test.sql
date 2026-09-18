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

ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);

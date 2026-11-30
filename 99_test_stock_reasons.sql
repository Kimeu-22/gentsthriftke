-- ============================================================================
-- GentsThriftKe — stock movement reasons for transfers (37_stock_reasons.sql)
-- psql only, rolled back at the end. Self-contained: makes its own shop, staff and product.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_stock_reasons.sql
-- Output lines starting FAIL are failures (CI greps for them).
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.ok(label text, passed boolean)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN COALESCE(passed, false) THEN 'PASS  ' ELSE 'FAIL  ' END || label;
$$;
CREATE OR REPLACE FUNCTION pg_temp.expect_err(label text, stmt text, want text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'FAIL  ' || label || '  (no error raised, wanted ' || want || ')';
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want THEN 'PASS  ' || label
              ELSE 'FAIL  ' || label || '  (got ' || SQLSTATE || ' ' || SQLERRM || ', wanted ' || want || ')' END;
END $$;

\set sa 'f9000001-0000-4000-8000-000000000001'
\set ao 'f9100001-0000-4000-8000-000000000001'
\set aa 'f9100002-0000-4000-8000-000000000002'
\set tee 'f9200001-0000-4000-8000-000000000001'
\set west 'f9300001-0000-4000-8000-000000000001'

INSERT INTO shop (id, name) VALUES (:'sa', 'Transfer Reason Shop');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'Owner',     '254765000001', 'owner',     crypt('1234', gen_salt('bf')), :'sa', true),
  (:'aa', 'Attendant', '254765000002', 'attendant', crypt('5678', gen_salt('bf')), :'sa', true);
INSERT INTO location (id, shop_id, name) VALUES (:'west', :'sa', 'Westlands');
INSERT INTO product (id, shop_id, name, category, sell_price) VALUES (:'tee', :'sa', 'Transfer Tee', 'Shirts', 1000);
INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id) VALUES (:'tee', 10, 400, 'delivery', :'ao', :'sa');

\echo ''
\echo '=== the list of reasons ==='
SELECT pg_temp.ok('the seven old reasons are unchanged, in the same order, and the two new ones follow them',
  (SELECT array_agg(r::text ORDER BY ord) FROM unnest(enum_range(NULL::movement_reason)) WITH ORDINALITY AS u(r, ord))
  = ARRAY['delivery','sale','sale_void','return','write_off','count_adjust','opening_balance','transfer_out','transfer_in']);

\echo ''
\echo '=== who can use them ==='
SELECT set_config('app.staff_id', :'aa', true) AS acting_as \gset
SET LOCAL ROLE gt_attendant;
SELECT pg_temp.expect_err('an attendant cannot move stock out of a branch',
  format('INSERT INTO stock_movement (product_id, qty_delta, reason, staff_id) VALUES (%L, -1, %L, %L)', :'tee', 'transfer_out', :'aa'), '42501');
SELECT pg_temp.expect_err('an attendant cannot move stock into a branch',
  format('INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id) VALUES (%L, 1, 400, %L, %L)', :'tee', 'transfer_in', :'aa'), '42501');
RESET ROLE;
SELECT pg_temp.expect_err('stock coming in must still carry its cost',
  format('INSERT INTO stock_movement (product_id, qty_delta, reason, staff_id, shop_id) VALUES (%L, 1, %L, %L, %L)', :'tee', 'transfer_in', :'ao', :'sa'), '23514');

\echo ''
\echo '=== a transfer must not look like new stock in the money figures ==='
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT on_hand AS on_hand0, stock_value_cost AS value0, first_stocked AS first0 FROM v_stock_on_hand WHERE product_id = :'tee' \gset
SELECT fn_avg_cost(:'tee') AS cost0, count(*) AS shrink0 FROM v_shrinkage \gset
SET LOCAL ROLE gt_owner;
INSERT INTO stock_movement (product_id, location_id, qty_delta, reason, staff_id)
  SELECT :'tee', id, -4, 'transfer_out', :'ao' FROM location WHERE shop_id = :'sa' AND is_default;
-- a deliberately different cost on the way in: it must not move the average cost
INSERT INTO stock_movement (product_id, location_id, qty_delta, unit_cost, reason, staff_id)
  VALUES (:'tee', :'west', 4, 999, 'transfer_in', :'ao');
RESET ROLE;
SELECT pg_temp.ok('the owner can record both halves, and each lands on its branch',
  (SELECT string_agg(l.name || ':' || x.q, ' ' ORDER BY l.name)
     FROM (SELECT location_id, sum(qty_delta) AS q FROM stock_movement WHERE product_id = :'tee' GROUP BY 1) x
     JOIN location l ON l.id = x.location_id) = 'Main:6 Westlands:4');
SELECT pg_temp.ok('stock on hand for the shop is unchanged',
  (SELECT on_hand FROM v_stock_on_hand WHERE product_id = :'tee') = :on_hand0);
SELECT pg_temp.ok('average cost and stock value are unchanged',
  fn_avg_cost(:'tee') = :cost0 AND (SELECT stock_value_cost FROM v_stock_on_hand WHERE product_id = :'tee') = :value0);
SELECT pg_temp.ok('nothing appears as lost stock, and the first-stocked date is unchanged',
  (SELECT count(*) FROM v_shrinkage) = :shrink0
  AND (SELECT first_stocked FROM v_stock_on_hand WHERE product_id = :'tee') = :'first0'::timestamptz);

SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;

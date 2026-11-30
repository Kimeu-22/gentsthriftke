-- ============================================================================
-- GentsThriftKe — every record says where it happened and which variant (36_backfill_variant_location.sql)
-- psql only, rolled back at the end. It first checks the rows the database already has, which is
-- the backfill's result, then makes its own shop to check the guards 36_ switched off are back on.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_backfill_locations.sql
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

\echo ''
\echo '=== nothing is left empty ==='
SELECT pg_temp.ok('every sale, shift and cash-out has a branch',
  NOT EXISTS (SELECT 1 FROM sale WHERE location_id IS NULL)
  AND NOT EXISTS (SELECT 1 FROM shift WHERE location_id IS NULL)
  AND NOT EXISTS (SELECT 1 FROM cash_out WHERE location_id IS NULL));
SELECT pg_temp.ok('every stock movement has a branch and a variant',
  NOT EXISTS (SELECT 1 FROM stock_movement WHERE location_id IS NULL OR variant_id IS NULL));
SELECT pg_temp.ok('every sale line and write-off request has a variant',
  NOT EXISTS (SELECT 1 FROM sale_line WHERE variant_id IS NULL)
  AND NOT EXISTS (SELECT 1 FROM writeoff_request WHERE variant_id IS NULL));

\echo ''
\echo '=== what is filled in is consistent ==='
SELECT pg_temp.ok('a branch always belongs to the record''s own shop',
  NOT EXISTS (SELECT 1 FROM sale x JOIN location l ON l.id = x.location_id WHERE l.shop_id <> x.shop_id)
  AND NOT EXISTS (SELECT 1 FROM shift x JOIN location l ON l.id = x.location_id WHERE l.shop_id <> x.shop_id)
  AND NOT EXISTS (SELECT 1 FROM cash_out x JOIN location l ON l.id = x.location_id WHERE l.shop_id <> x.shop_id)
  AND NOT EXISTS (SELECT 1 FROM stock_movement x JOIN location l ON l.id = x.location_id WHERE l.shop_id <> x.shop_id));
SELECT pg_temp.ok('a variant always belongs to the record''s own product',
  NOT EXISTS (SELECT 1 FROM sale_line x JOIN variant v ON v.id = x.variant_id WHERE v.product_id <> x.product_id)
  AND NOT EXISTS (SELECT 1 FROM stock_movement x JOIN variant v ON v.id = x.variant_id WHERE v.product_id <> x.product_id)
  AND NOT EXISTS (SELECT 1 FROM writeoff_request x JOIN variant v ON v.id = x.variant_id WHERE v.product_id <> x.product_id));
SELECT pg_temp.ok('stock moved by a sale or its void is at the sale''s branch',
  NOT EXISTS (SELECT 1 FROM stock_movement m JOIN sale s ON s.id = m.sale_id
               WHERE m.reason IN ('sale', 'sale_void') AND m.location_id IS DISTINCT FROM s.location_id));
SELECT pg_temp.ok('stock counted by variant adds up to stock counted by product, so no stock moved',
  NOT EXISTS (
    SELECT 1 FROM (SELECT product_id, sum(qty_delta) AS q FROM stock_movement GROUP BY 1) a
     LEFT JOIN (SELECT v.product_id, sum(m.qty_delta) AS q FROM stock_movement m JOIN variant v ON v.id = m.variant_id GROUP BY 1) b
       USING (product_id)
     WHERE a.q IS DISTINCT FROM b.q));

\echo ''
\echo '=== the links are enforced for old rows too, and the guards are back on ==='
SELECT pg_temp.ok('all ten foreign keys from 35_ are validated',
  (SELECT count(*) = 10 AND bool_and(convalidated) FROM pg_constraint WHERE conname IN (
     'staff_location_fk', 'sale_location_fk', 'shift_location_fk', 'cash_out_location_fk', 'stock_movement_location_fk',
     'stock_movement_variant_fk', 'stock_movement_variant_prod_fk', 'writeoff_request_variant_fk',
     'writeoff_request_variant_prod_fk', 'sale_line_variant_prod_fk')));
SELECT pg_temp.ok('the cash-out guard and the sale audit are switched on',
  (SELECT count(*) = 2 AND bool_and(tgenabled = 'O') FROM pg_trigger
    WHERE (tgrelid, tgname) IN (('public.cash_out'::regclass, 'cash_out_immutable'), ('public.sale'::regclass, 'audit_sale'))));

\set sa 'f8000001-0000-4000-8000-000000000001'
\set ao 'f8100001-0000-4000-8000-000000000001'
\set tee 'f8200001-0000-4000-8000-000000000001'
INSERT INTO shop (id, name) VALUES (:'sa', 'Backfill Branch Shop');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active)
  VALUES (:'ao', 'Owner', '254766000001', 'owner', crypt('1234', gen_salt('bf')), :'sa', true);
INSERT INTO product (id, shop_id, name, category, sell_price) VALUES (:'tee', :'sa', 'Backfill Tee', 'Shirts', 1000);
INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id) VALUES (:'tee', 5, 400, 'delivery', :'ao', :'sa');
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT sp_record_cash_out('f8300001-0000-4000-8000-000000000001', 100, 'bank_drop') AS co \gset
SELECT sp_record_sale('f8400001-0000-4000-8000-000000000001', :'ao',
  jsonb_build_array(jsonb_build_object('product_id', :'tee', 'qty', 1, 'unit_price', 1000)), '[]'::jsonb) AS sold \gset

SELECT pg_temp.expect_err('a cash-out still cannot be edited',
  format('UPDATE cash_out SET note = %L WHERE id = %s', 'tamper', :'co'), 'P0001');
SELECT pg_temp.expect_err('nor moved to another branch',
  format('UPDATE cash_out SET location_id = NULL WHERE id = %s', :'co'), 'P0001');
SELECT count(*) AS audited FROM audit_log WHERE table_name = 'sale' AND row_id = :'sold' \gset
UPDATE sale SET note = 'edited' WHERE id = :'sold';
SELECT pg_temp.ok('an edit to a sale is still written to the audit log',
  (SELECT count(*) FROM audit_log WHERE table_name = 'sale' AND row_id = :'sold') = :audited + 1);

SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;

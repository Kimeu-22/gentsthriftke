-- ============================================================================
-- GentsThriftKe — a sale line keeps what was sold (38_sale_line_snapshot.sql)
-- psql only, rolled back at the end. Self-contained: makes its own shop, staff and
-- products, so it does not need any seed data.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_sale_line_snapshot.sql
-- Output lines starting FAIL are failures (CI greps for them).
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.ok(label text, passed boolean)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN COALESCE(passed, false) THEN 'PASS  ' ELSE 'FAIL  ' END || label;
$$;
-- one item sold through today's unchanged sale function, called the way the phone calls it
CREATE OR REPLACE FUNCTION pg_temp.sell(p_key uuid, p_staff uuid, p_product uuid) RETURNS uuid
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('app.staff_id', p_staff::text, true);
  RETURN sp_record_sale(p_key, p_staff,
    jsonb_build_array(jsonb_build_object('product_id', p_product, 'qty', 1, 'unit_price', 1)), '[]'::jsonb);
END $$;
-- everything a sale's one line remembers, as one text
CREATE OR REPLACE FUNCTION pg_temp.kept(p_sale uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT concat_ws('|', product_name, variant_label, COALESCE(sku, '-'), COALESCE(barcode, '-'), COALESCE(brand_name, '-'),
                   COALESCE(category_name, '-'), COALESCE(size_label, '-'), COALESCE(colour_label, '-'), unit_price)
    FROM sale_line WHERE sale_id = p_sale;
$$;

\set sa 'fa000001-0000-4000-8000-000000000001'
\set ao 'fa100001-0000-4000-8000-000000000001'
\set aa 'fa100002-0000-4000-8000-000000000002'
\set brand 'fa300001-0000-4000-8000-000000000001'
\set tops 'fa300002-0000-4000-8000-000000000002'
\set tee 'fa200001-0000-4000-8000-000000000001'
\set mens 'fa200002-0000-4000-8000-000000000002'
\set low 'fa200003-0000-4000-8000-000000000003'

\echo ''
\echo '=== older lines ==='
SELECT pg_temp.ok('every sale line already saved has a name and a variant label',
  NOT EXISTS (SELECT 1 FROM sale_line WHERE product_name IS NULL OR variant_label IS NULL));

INSERT INTO shop (id, name) VALUES (:'sa', 'Snapshot Shop');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'Owner',     '254764000001', 'owner',     crypt('1234', gen_salt('bf')), :'sa', true),
  (:'aa', 'Attendant', '254764000002', 'attendant', crypt('5678', gen_salt('bf')), :'sa', true);
SELECT fn_seed_standard_options(:'sa') AS seeded \gset
INSERT INTO brand (id, shop_id, name) VALUES (:'brand', :'sa', 'Nike');
INSERT INTO category (id, shop_id, name) VALUES (:'tops', :'sa', 'Tops');
INSERT INTO product (id, shop_id, name, category, sell_price, sku, brand_id, category_id) VALUES
  (:'tee',  :'sa', 'Snapshot Tee', 'Tops', 1200, 'TEE-M-NAVY', :'brand', :'tops');
INSERT INTO product (id, shop_id, name, category, sell_price) VALUES
  (:'mens', :'sa', 'Linen Shirt', 'Men''s Wear', 900),
  (:'low',  :'sa', 'Leather Belt', 'accessories', 400);
-- give the T-shirt's one variant a size, a colour and a barcode
INSERT INTO product_option (shop_id, product_id, option_type_id, kind, position)
  SELECT :'sa', :'tee', id, kind, CASE kind WHEN 'size' THEN 1 ELSE 2 END
    FROM option_type WHERE shop_id = :'sa' AND name IN ('Size (letters)', 'Colour');
INSERT INTO variant_option_value (shop_id, variant_id, product_id, option_type_id, option_value_id)
  SELECT :'sa', v.id, v.product_id, po.option_type_id, ov.id
    FROM variant v
    JOIN product_option po ON po.product_id = v.product_id
    JOIN option_value ov ON ov.option_type_id = po.option_type_id AND ov.label IN ('M', 'Navy')
   WHERE v.product_id = :'tee';
UPDATE variant SET barcode = '600200000001' WHERE product_id = :'tee';
INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id)
  SELECT p, 10, 100, 'delivery', :'ao', :'sa' FROM unnest(ARRAY[:'tee', :'mens', :'low']::uuid[]) p;

\echo ''
\echo '=== a new line, from the unchanged sale function ==='
SELECT pg_temp.sell('fa400001-0000-4000-8000-000000000001', :'aa', :'tee') AS s_tee \gset
SELECT pg_temp.ok('it keeps name, variant, SKU, barcode, brand, category, size, colour and price',
  pg_temp.kept(:'s_tee') = 'Snapshot Tee|M / Navy|TEE-M-NAVY|600200000001|Nike|Tops|M|Navy|1200.00');

-- the category link taken off, so the typed text is used
UPDATE product SET category_id = NULL WHERE id IN (:'mens', :'low');
SELECT pg_temp.sell('fa400002-0000-4000-8000-000000000002', :'aa', :'mens') AS s_mens \gset
SELECT pg_temp.sell('fa400003-0000-4000-8000-000000000003', :'aa', :'low') AS s_low \gset
SELECT pg_temp.ok('without a linked category the shop''s spelling is kept: Men''s stays Men''s',
  pg_temp.kept(:'s_mens') = 'Linen Shirt||-|-|-|Men''s Wear|-|-|900.00');
SELECT pg_temp.ok('a name typed all in lower case gets a capital',
  pg_temp.kept(:'s_low') = 'Leather Belt||-|-|-|Accessories|-|-|400.00');

\echo ''
\echo '=== the point of it all: change everything afterwards ==='
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
UPDATE product SET name = 'Renamed Tee', category = 'Archive', brand_id = NULL, sku = 'TEE-2', sell_price = 1500 WHERE id = :'tee';
UPDATE brand SET name = 'Adidas' WHERE id = :'brand';
UPDATE category SET name = 'Old Tops' WHERE id = :'tops';
UPDATE variant SET barcode = '600299999999' WHERE product_id = :'tee';
UPDATE option_value SET label = 'Dark Blue' WHERE shop_id = :'sa' AND label = 'Navy';
SELECT pg_temp.ok('after renaming, re-branding, re-labelling and re-pricing, the sold line is unchanged',
  pg_temp.kept(:'s_tee') = 'Snapshot Tee|M / Navy|TEE-M-NAVY|600200000001|Nike|Tops|M|Navy|1200.00');
SELECT pg_temp.sell('fa400004-0000-4000-8000-000000000004', :'aa', :'tee') AS s_after \gset
-- Archive, not Old Tops: changing the typed category also moves the product to that category (33_)
SELECT pg_temp.ok('a sale made after the changes keeps the new names',
  pg_temp.kept(:'s_after') = 'Renamed Tee|M / Dark Blue|TEE-2|600299999999|-|Archive|M|Dark Blue|1500.00');
SELECT pg_temp.ok('the phone sending the first sale again changes nothing',
  pg_temp.sell('fa400001-0000-4000-8000-000000000001', :'aa', :'tee') = :'s_tee'::uuid
  AND pg_temp.kept(:'s_tee') = 'Snapshot Tee|M / Navy|TEE-M-NAVY|600200000001|Nike|Tops|M|Navy|1200.00');
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT sp_void_sale(:'s_tee', :'ao', 'wrong size') AS voided \gset
SELECT pg_temp.ok('voiding it still works and leaves what it remembers',
  (SELECT status = 'void' FROM sale WHERE id = :'s_tee')
  AND pg_temp.kept(:'s_tee') = 'Snapshot Tee|M / Navy|TEE-M-NAVY|600200000001|Nike|Tops|M|Navy|1200.00');

\echo ''
\echo '=== a value the caller gives ==='
INSERT INTO sale (client_uuid, staff_id, shop_id) VALUES ('fa400005-0000-4000-8000-000000000005', :'aa', :'sa');
INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost, product_name)
  SELECT id, :'tee', 1, 1500, 100, 'Name on the paper receipt' FROM sale WHERE client_uuid = 'fa400005-0000-4000-8000-000000000005';
SELECT pg_temp.ok('it is kept, and the rest is filled in',
  (SELECT product_name = 'Name on the paper receipt' AND size_label = 'M' AND variant_label = 'M / Dark Blue'
     FROM sale_line l JOIN sale s ON s.id = l.sale_id WHERE s.client_uuid = 'fa400005-0000-4000-8000-000000000005'));

\echo ''
\echo '=== safety ==='
SELECT pg_temp.ok('the new trigger function is not open to everyone',
  NOT EXISTS (SELECT 1 FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
               WHERE p.oid = 'public.trg_sale_line_snapshot()'::regprocedure AND a.grantee = 0));
SELECT pg_temp.ok('an attendant still cannot read sale lines at all',
  NOT has_table_privilege('gt_attendant', 'public.sale_line', 'SELECT')
  AND NOT has_any_column_privilege('gt_attendant', 'public.sale_line', 'SELECT'));
SELECT pg_temp.ok('filling the snapshot does not depend on a helper a later step may remove',
  (SELECT prosrc NOT LIKE '%fn_category_name%' FROM pg_proc WHERE oid = 'public.trg_sale_line_snapshot()'::regprocedure));

SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;

-- ============================================================================
-- GentsThriftKe — variants: what is actually sold and stocked (32_variants.sql)
-- psql only, rolled back at the end. Self-contained: makes its own two shops, staff and
-- products, so it does not need any seed data.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_variants.sql
-- Output lines starting FAIL are failures (CI greps for them).
-- Two saves at the same moment need two connections: see 99_test_variants_overlap.mjs.
-- ============================================================================

BEGIN;

-- 33_ adds temporary rules that give every new product a variant and a category. This suite tests
-- its own tables on their own, so it switches those rules off inside this transaction. The ROLLBACK
-- at the end switches them back on. 99_test_backfill_catalogue.sql tests the rules themselves.
DO $$ DECLARE t text; BEGIN
  FOREACH t IN ARRAY ARRAY['product_default_variant', 'product_needs_variant', 'product_link_category'] LOOP
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.product'::regclass AND tgname = t) THEN
      EXECUTE format('ALTER TABLE public.product DISABLE TRIGGER %I', t);
    END IF;
  END LOOP;
END $$;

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
              ELSE 'FAIL  ' || label || '  (got ' || SQLSTATE || ', wanted ' || want || ')' END;
END $$;
-- how many rows a statement changed, for "it ran but touched nothing" checks
CREATE OR REPLACE FUNCTION pg_temp.changed(stmt text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN EXECUTE stmt; GET DIAGNOSTICS n = ROW_COUNT; RETURN n; END $$;
-- The variant rules are checked when a save is committed. These two run the statements, then
-- force those checks, which is what COMMIT would do.
CREATE OR REPLACE FUNCTION pg_temp.refused_at_save(label text, stmts text, want text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmts;
  SET CONSTRAINTS ALL IMMEDIATE;
  RAISE EXCEPTION 'accepted' USING ERRCODE = 'ZZ999';       -- undo what should have been refused
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want THEN 'PASS  ' || label
              WHEN SQLSTATE = 'ZZ999' THEN 'FAIL  ' || label || '  (accepted, wanted ' || want || ')'
              ELSE 'FAIL  ' || label || '  (got ' || SQLSTATE || ' ' || SQLERRM || ', wanted ' || want || ')' END;
END $$;
CREATE OR REPLACE FUNCTION pg_temp.saves(label text, stmts text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmts;
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  RETURN 'PASS  ' || label;
EXCEPTION WHEN OTHERS THEN
  RETURN 'FAIL  ' || label || '  (' || SQLSTATE || ' ' || SQLERRM || ')';
END $$;
-- make one variant with its option values, found by label among the rows the caller can see
CREATE OR REPLACE FUNCTION pg_temp.add_variant(p_product uuid, p_sku text, p_labels text[] DEFAULT '{}', p_price numeric DEFAULT 1000)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_id uuid;
BEGIN
  INSERT INTO variant (shop_id, product_id, sku, sell_price)
    SELECT shop_id, id, p_sku, p_price FROM product WHERE id = p_product RETURNING id INTO v_id;
  INSERT INTO variant_option_value (shop_id, variant_id, product_id, option_type_id, option_value_id)
    SELECT po.shop_id, v_id, po.product_id, po.option_type_id, ov.id
      FROM product_option po JOIN option_value ov ON ov.option_type_id = po.option_type_id
     WHERE po.product_id = p_product AND ov.label = ANY (p_labels);
  RETURN v_id;
END $$;
-- the id of an option value by its label, within one product's options
CREATE OR REPLACE FUNCTION pg_temp.val(p_product uuid, p_label text) RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT ov.id FROM product_option po JOIN option_value ov ON ov.option_type_id = po.option_type_id
   WHERE po.product_id = p_product AND ov.label = p_label;
$$;

\set sa 'f5000001-0000-4000-8000-000000000001'
\set sb 'f5000002-0000-4000-8000-000000000002'
\set ao 'f5100001-0000-4000-8000-000000000001'
\set aa 'f5100002-0000-4000-8000-000000000002'
\set bo 'f5100003-0000-4000-8000-000000000003'
\set tee 'f5200001-0000-4000-8000-000000000001'
\set cap 'f5200002-0000-4000-8000-000000000002'
\set mug 'f5200003-0000-4000-8000-000000000003'
\set bag 'f5200004-0000-4000-8000-000000000004'
\set sock 'f5200005-0000-4000-8000-000000000005'
\set pb  'f5200009-0000-4000-8000-000000000009'

INSERT INTO shop (id, name) VALUES (:'sa', 'Variant Shop A'), (:'sb', 'Variant Shop B');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'A Owner',     '254769000001', 'owner',     crypt('1234', gen_salt('bf')), :'sa', true),
  (:'aa', 'A Attendant', '254769000002', 'attendant', crypt('5678', gen_salt('bf')), :'sa', true),
  (:'bo', 'B Owner',     '254769000003', 'owner',     crypt('1234', gen_salt('bf')), :'sb', true);
INSERT INTO product (id, shop_id, name, category, sell_price) VALUES
  (:'tee',  :'sa', 'Crew T-Shirt', 'Shirts', 1000),
  (:'cap',  :'sa', 'Plain Cap',    'Hats',    300),
  (:'mug',  :'sa', 'Mug',          'Other',   400),
  (:'bag',  :'sa', 'Tote Bag',     'Other',   500),
  (:'sock', :'sa', 'Socks',        'Other',   200),
  (:'pb',   :'sb', 'Other Shirt',  'Shirts',  900);
SELECT fn_seed_standard_options(:'sa') AS seeded \gset
-- the T-shirt sells by size, then colour
INSERT INTO product_option (shop_id, product_id, option_type_id, kind, position)
  SELECT :'sa', :'tee', id, kind, CASE kind WHEN 'size' THEN 1 ELSE 2 END
    FROM option_type WHERE shop_id = :'sa' AND name IN ('Size (letters)', 'Colour');

\echo ''
\echo '=== the new tables are secured ==='
SELECT pg_temp.ok('row-level security is on for both tables',
  (SELECT bool_and(relrowsecurity) AND count(*) = 2 FROM pg_class
    WHERE oid IN ('public.variant'::regclass, 'public.variant_option_value'::regclass)));
SELECT pg_temp.ok('nothing is granted directly to gt_app or to everyone',
  NOT EXISTS (
    SELECT 1 FROM pg_class c, aclexplode(c.relacl) a
     WHERE c.oid IN ('public.variant'::regclass, 'public.variant_option_value'::regclass)
       AND a.grantee IN (0, 'gt_app'::regrole)));
SELECT pg_temp.ok('nobody in the app can delete from them',
  NOT has_table_privilege('gt_owner', 'public.variant', 'DELETE')
  AND NOT has_table_privilege('gt_owner', 'public.variant_option_value', 'DELETE'));
SELECT pg_temp.ok('the code lookup and labels are not open to everyone',
  NOT EXISTS (
    SELECT 1 FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     WHERE p.oid IN ('public.fn_find_variant_by_code(text)'::regprocedure, 'public.fn_variant_label(uuid)'::regprocedure,
                     'public.fn_variant_kind_label(uuid,text)'::regprocedure, 'public.trg_log_variant_price()'::regprocedure)
       AND a.grantee = 0));

\echo ''
\echo '=== six variants: three sizes by two colours ==='
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SET LOCAL ROLE gt_owner;
SELECT pg_temp.saves('the owner creates S, M and L in Black and Navy',
  format($q$SELECT pg_temp.add_variant(%L, 'TEE-' || s || '-' || c, ARRAY[s, c])
             FROM unnest(ARRAY['S','M','L']) s, unnest(ARRAY['Black','Navy']) c$q$, :'tee'));
SELECT pg_temp.ok('there are 6 variants, each with 2 option values',
  (SELECT count(*) FROM variant WHERE product_id = :'tee') = 6
  AND (SELECT count(*) FROM variant_option_value WHERE product_id = :'tee') = 12);
SELECT pg_temp.ok('the label reads "M / Navy", in the product''s option order',
  (SELECT fn_variant_label(id) FROM variant WHERE sku = 'TEE-M-Navy') = 'M / Navy');
SELECT pg_temp.ok('size and colour can be read separately',
  (SELECT fn_variant_kind_label(id, 'size') || '+' || fn_variant_kind_label(id, 'colour')
     FROM variant WHERE sku = 'TEE-L-Black') = 'L+Black');
SELECT pg_temp.ok('the product itself is not changed',
  (SELECT sell_price FROM product WHERE id = :'tee') = 1000);

\echo ''
\echo '=== a variant is complete and not a copy of another ==='
SELECT pg_temp.expect_err('it cannot have two values for one option',
  format($q$INSERT INTO variant_option_value (variant_id, product_id, option_type_id, option_value_id)
            SELECT id, product_id, (SELECT option_type_id FROM option_value WHERE id = pg_temp.val(%1$L, 'XL')), pg_temp.val(%1$L, 'XL')
              FROM variant WHERE sku = 'TEE-M-Navy'$q$, :'tee'), '23505');
SELECT pg_temp.expect_err('a value must belong to its option',
  format($q$UPDATE variant_option_value SET option_value_id = pg_temp.val(%L, 'Red')
            WHERE variant_id = (SELECT id FROM variant WHERE sku = 'TEE-M-Navy')
              AND option_type_id = (SELECT id FROM option_type WHERE name = 'Size (letters)')$q$, :'tee'), '23503');
SELECT pg_temp.expect_err('it can only use options its product uses',
  $q$INSERT INTO variant_option_value (variant_id, product_id, option_type_id, option_value_id)
     SELECT v.id, v.product_id, ov.option_type_id, ov.id FROM variant v, option_value ov JOIN option_type ot ON ot.id = ov.option_type_id
      WHERE v.sku = 'TEE-S-Black' AND ot.name = 'Waist (inches)' AND ov.label = '32'$q$, '23503');
SELECT pg_temp.refused_at_save('a variant with a missing value is refused',
  format($q$SELECT pg_temp.add_variant(%L, 'TEE-HALF', ARRAY['XL'])$q$, :'tee'), '23514');
SELECT pg_temp.refused_at_save('a second active "M / Navy" is refused',
  format($q$SELECT pg_temp.add_variant(%L, 'TEE-COPY', ARRAY['M','Navy'])$q$, :'tee'), '23505');
SELECT pg_temp.saves('a switched-off copy may be kept',
  format($q$DO $d$ DECLARE v uuid; BEGIN
              INSERT INTO variant (product_id, sku, sell_price, active) VALUES (%1$L, 'TEE-OLD', 1000, false) RETURNING id INTO v;
              INSERT INTO variant_option_value (variant_id, product_id, option_type_id, option_value_id)
                SELECT v, %1$L, option_type_id, id FROM option_value WHERE id IN (pg_temp.val(%1$L, 'M'), pg_temp.val(%1$L, 'Navy'));
            END $d$$q$, :'tee'));
SELECT pg_temp.refused_at_save('switching that copy on is refused',
  $q$UPDATE variant SET active = true WHERE sku = 'TEE-OLD'$q$, '23505');
SELECT pg_temp.saves('a product with no options has its one variant',
  format($q$SELECT pg_temp.add_variant(%L, 'CAP-1')$q$, :'cap'));
SELECT pg_temp.refused_at_save('and cannot have a second active one',
  format($q$SELECT pg_temp.add_variant(%L, 'CAP-2')$q$, :'cap'), '23505');
SELECT pg_temp.saves('a wrong size can be corrected to a free one',
  format($q$UPDATE variant_option_value SET option_value_id = pg_temp.val(%L, 'XL')
            WHERE variant_id = (SELECT id FROM variant WHERE sku = 'TEE-L-Navy')
              AND option_type_id = (SELECT id FROM option_type WHERE name = 'Size (letters)')$q$, :'tee'));
SELECT pg_temp.refused_at_save('it cannot be changed to a size already taken',
  format($q$UPDATE variant_option_value SET option_value_id = pg_temp.val(%L, 'S')
            WHERE variant_id = (SELECT id FROM variant WHERE sku = 'TEE-L-Navy')
              AND option_type_id = (SELECT id FROM option_type WHERE name = 'Size (letters)')$q$, :'tee'), '23505');

\echo ''
\echo '=== moving things cannot get round the rules ==='
SELECT pg_temp.refused_at_save('values cannot be moved off a variant, leaving it with none',
  format($q$DO $d$ DECLARE v uuid; BEGIN
              INSERT INTO variant (product_id, sku, sell_price) VALUES (%L, 'TEE-TAKER', 1000) RETURNING id INTO v;
              UPDATE variant_option_value SET variant_id = v WHERE variant_id = (SELECT id FROM variant WHERE sku = 'TEE-S-Navy');
            END $d$$q$, :'tee'), '23514');
SELECT pg_temp.saves('(setup) the mug and the bag get their one variant each',
  format($q$SELECT pg_temp.add_variant(%L, 'MUG-1'), pg_temp.add_variant(%L, 'BAG-1')$q$, :'mug', :'bag'));
SELECT pg_temp.expect_err('a variant cannot be moved to another product',
  format($q$UPDATE variant SET product_id = %L WHERE sku = 'MUG-1'$q$, :'bag'), '23514');
-- socks use a size, and have no variants yet; moving that choice onto the cap would leave the cap's variant without a size
INSERT INTO product_option (product_id, option_type_id, kind)
  SELECT :'sock', id, kind FROM option_type WHERE name = 'Size (letters)';
SELECT pg_temp.refused_at_save('an option cannot be moved onto a product whose variant has no value for it',
  format($q$UPDATE product_option SET product_id = %L WHERE product_id = %L$q$, :'cap', :'sock'), '23514');
SELECT pg_temp.refused_at_save('an option cannot be added to a product whose variant has no value for it',
  format($q$INSERT INTO product_option (product_id, option_type_id, kind) SELECT %L, id, kind FROM option_type WHERE name = 'Colour'$q$, :'cap'), '23514');

\echo ''
\echo '=== SKU and barcode (the barcode feature itself is on hold) ==='
SELECT pg_temp.expect_err('a SKU is used once per shop, ignoring case',
  format($q$INSERT INTO variant (product_id, sku, sell_price, active) VALUES (%L, 'tee-m-navy', 900, false)$q$, :'mug'), '23505');
SELECT pg_temp.ok('a barcode keeps its leading zeros',
  pg_temp.changed($q$UPDATE variant SET barcode = '0012345678905' WHERE sku = 'TEE-S-Navy'$q$) = 1);
SELECT pg_temp.ok('and is stored exactly as typed',
  (SELECT barcode FROM variant WHERE sku = 'TEE-S-Navy') = '0012345678905');
SELECT pg_temp.expect_err('a barcode is used once per shop',
  $q$UPDATE variant SET barcode = '0012345678905' WHERE sku = 'TEE-M-Black'$q$, '23505');
SELECT pg_temp.expect_err('a barcode must look like one',
  $q$UPDATE variant SET barcode = 'ab' WHERE sku = 'TEE-M-Black'$q$, '23514');
SELECT pg_temp.expect_err('a price cannot be negative',
  $q$UPDATE variant SET sell_price = -1 WHERE sku = 'TEE-M-Black'$q$, '23514');
SELECT pg_temp.ok('lookup by barcode finds the variant',
  (SELECT matched_on = 'barcode' AND variant_id = (SELECT id FROM variant WHERE sku = 'TEE-S-Navy')
     FROM fn_find_variant_by_code('0012345678905')));
SELECT pg_temp.ok('lookup by SKU ignores case and spare spaces',
  (SELECT matched_on FROM fn_find_variant_by_code('  tee-s-navy ')) = 'sku');
SELECT pg_temp.ok('an unknown code finds nothing', NOT EXISTS (SELECT 1 FROM fn_find_variant_by_code('NOPE-0000')));
UPDATE variant SET barcode = 'CAP-1' WHERE sku = 'MUG-1';
SELECT pg_temp.ok('when one code is a barcode and another''s SKU, the barcode wins',
  (SELECT count(*) = 1 AND bool_and(matched_on = 'barcode' AND product_id = :'mug'::uuid) FROM fn_find_variant_by_code('CAP-1')));
SELECT pg_temp.ok('a switched-off variant is not found', NOT EXISTS (SELECT 1 FROM fn_find_variant_by_code('TEE-OLD')));

\echo ''
\echo '=== price changes are recorded ==='
UPDATE variant SET sell_price = 1200 WHERE sku = 'TEE-M-Navy';
UPDATE variant SET sell_price = 1200 WHERE sku = 'TEE-M-Navy';
SELECT pg_temp.ok('logged once, with who changed it and the old price',
  (SELECT count(*) = 1 AND bool_and(old_price = 1000 AND new_price = 1200 AND changed_by = :'ao'::uuid)
     FROM price_change WHERE variant_id = (SELECT id FROM variant WHERE sku = 'TEE-M-Navy')));
RESET ROLE;
SELECT pg_temp.ok('new variants are in the audit log under the right shop',
  (SELECT count(*) >= 6 AND bool_and(shop_id = :'sa'::uuid) FROM audit_log WHERE table_name = 'variant'
      AND row_id IN (SELECT id::text FROM variant WHERE shop_id = :'sa')));
SELECT set_config('app.staff_id', '', true) AS acting_as \gset
SELECT pg_temp.expect_err('a price change with no named person is refused',
  $q$UPDATE variant SET sell_price = 5 WHERE sku = 'TEE-M-Black'$q$, '23502');
SELECT pg_temp.expect_err('even the administrator cannot move a variant to another product',
  format($q$UPDATE variant SET product_id = %L WHERE sku = 'MUG-1'$q$, :'bag'), '23514');

\echo ''
\echo '=== one shop cannot reach another ==='
SELECT set_config('app.staff_id', :'bo', true) AS acting_as \gset
SET LOCAL ROLE gt_owner;
SELECT pg_temp.ok('another shop''s owner sees none of these variants', (SELECT count(*) FROM variant) = 0);
SELECT pg_temp.ok('and cannot look up this shop''s barcode', NOT EXISTS (SELECT 1 FROM fn_find_variant_by_code('0012345678905')));
SELECT pg_temp.expect_err('and cannot add a variant to this shop''s product',
  format($q$INSERT INTO variant (product_id, sell_price) VALUES (%L, 1)$q$, :'tee'), '23503');
SELECT pg_temp.saves('may use the same barcode in their own shop',
  format($q$INSERT INTO variant (product_id, barcode, sell_price) VALUES (%L, '0012345678905', 900)$q$, :'pb'));
RESET ROLE;

\echo ''
\echo '=== the attendant may look, not touch ==='
SELECT set_config('app.staff_id', :'aa', true) AS acting_as \gset
SET LOCAL ROLE gt_attendant;
SELECT pg_temp.ok('reads their own shop''s variants only',
  (SELECT count(*) >= 9 AND bool_and(shop_id = :'sa'::uuid) FROM variant));
SELECT pg_temp.ok('can look up a code', EXISTS (SELECT 1 FROM fn_find_variant_by_code('TEE-S-Navy')));
SELECT pg_temp.expect_err('cannot change a price',
  $q$UPDATE variant SET sell_price = 1 WHERE sku = 'TEE-S-Navy'$q$, '42501');
SELECT pg_temp.expect_err('cannot add a variant',
  format($q$INSERT INTO variant (product_id, sell_price) VALUES (%L, 1)$q$, :'bag'), '42501');
RESET ROLE;

ROLLBACK;

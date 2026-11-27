-- ============================================================================
-- GentsThriftKe — every product has a variant and a category, and today's app keeps
-- working (33_backfill_catalogue.sql)
-- psql only, rolled back at the end. Makes its own two shops and staff, so it does not
-- need seed data. The first checks also look at every product already in the database.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_backfill_catalogue.sql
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
  SET CONSTRAINTS ALL IMMEDIATE;
  RAISE EXCEPTION 'accepted' USING ERRCODE = 'ZZ999';       -- undo what should have been refused
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want THEN 'PASS  ' || label
              WHEN SQLSTATE = 'ZZ999' THEN 'FAIL  ' || label || '  (accepted, wanted ' || want || ')'
              ELSE 'FAIL  ' || label || '  (got ' || SQLSTATE || ' ' || SQLERRM || ', wanted ' || want || ')' END;
END $$;
-- run statements, then force the checks that COMMIT would run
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
-- the one variant of a product, and its category, found by product name in one shop
CREATE OR REPLACE FUNCTION pg_temp.v(p_name text) RETURNS variant LANGUAGE sql STABLE AS $$
  SELECT v.* FROM variant v JOIN product p ON p.id = v.product_id
   WHERE p.name = p_name AND p.shop_id = 'f6000001-0000-4000-8000-000000000001';
$$;
CREATE OR REPLACE FUNCTION pg_temp.cat(p_name text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT c.name FROM product p LEFT JOIN category c ON c.id = p.category_id
   WHERE p.name = p_name AND p.shop_id = 'f6000001-0000-4000-8000-000000000001';
$$;
CREATE OR REPLACE FUNCTION pg_temp.categories_of(p_shop uuid) RETURNS bigint LANGUAGE sql STABLE AS $$
  SELECT count(*) FROM category WHERE shop_id = p_shop;
$$;

\set sa 'f6000001-0000-4000-8000-000000000001'
\set sb 'f6000002-0000-4000-8000-000000000002'
\set ao 'f6100001-0000-4000-8000-000000000001'
\set bo 'f6100003-0000-4000-8000-000000000003'

\echo ''
\echo '=== every product already in the database ==='
SELECT pg_temp.ok('has at least one variant',
  NOT EXISTS (SELECT 1 FROM product p WHERE NOT EXISTS (SELECT 1 FROM variant v WHERE v.product_id = p.id)));
SELECT pg_temp.ok('with one variant, has the same price, reorder level and on/off setting as it',
  NOT EXISTS (SELECT 1 FROM product p JOIN variant v ON v.product_id = p.id
               WHERE (SELECT count(*) FROM variant x WHERE x.product_id = p.id) = 1
                 AND (v.sell_price <> p.sell_price OR v.reorder_level <> p.reorder_level OR v.active <> p.active)));
SELECT pg_temp.ok('with a category typed in, is linked to a category of its own shop',
  NOT EXISTS (SELECT 1 FROM product p WHERE btrim(p.category) <> ''
                 AND NOT EXISTS (SELECT 1 FROM category c WHERE c.id = p.category_id AND c.shop_id = p.shop_id)));
SELECT pg_temp.ok('the rules are switched on',
  (SELECT count(*) = 4 FROM pg_trigger WHERE tgrelid = 'public.product'::regclass AND tgenabled = 'O'
      AND tgname IN ('product_default_variant', 'product_sync_variant', 'product_link_category', 'product_needs_variant')));

INSERT INTO shop (id, name) VALUES (:'sa', 'Backfill Shop A'), (:'sb', 'Backfill Shop B');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'A Owner', '254760000001', 'owner', crypt('1234', gen_salt('bf')), :'sa', true),
  (:'bo', 'B Owner', '254760000003', 'owner', crypt('1234', gen_salt('bf')), :'sb', true);

\echo ''
\echo '=== adding a product the way the app does today ==='
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SET LOCAL ROLE gt_owner;
SELECT pg_temp.saves('the owner adds a product with a typed category',
  $q$INSERT INTO product (name, category, sell_price, reorder_level) VALUES ('Leather Belt', 'Accessories', 500, 3)$q$);
SELECT pg_temp.ok('it gets one variant with the same price and reorder level',
  (SELECT count(*) FROM variant) = 1 AND (pg_temp.v('Leather Belt')).sell_price = 500
  AND (pg_temp.v('Leather Belt')).reorder_level = 3 AND (pg_temp.v('Leather Belt')).active);
SELECT pg_temp.ok('and its category is created and linked', pg_temp.cat('Leather Belt') = 'Accessories');
SELECT pg_temp.saves('(setup) more products with differently typed categories',
  $q$INSERT INTO product (name, category, sell_price) VALUES
       ('Silver Chain', '  ACCESSORIES ', 900), ('Work Shirt', 'men''s wear', 800),
       ('Kids Cap', 'Kid''s Hats', 300), ('No Category', '   ', 100)$q$);
SELECT pg_temp.ok('different capitals and spaces reuse the same category',
  pg_temp.cat('Silver Chain') = 'Accessories');
SELECT pg_temp.ok('a name typed in lower case gets a capital first letter, apostrophe left alone',
  pg_temp.cat('Work Shirt') = 'Men''s wear');
SELECT pg_temp.ok('the shop''s own capitals are kept', pg_temp.cat('Kids Cap') = 'Kid''s Hats');
SELECT pg_temp.ok('an empty category links to nothing, and no empty category is made',
  pg_temp.cat('No Category') IS NULL AND pg_temp.categories_of(:'sa') = 3);

\echo ''
\echo '=== editing a product the way the app does today ==='
UPDATE product SET sell_price = 650 WHERE name = 'Leather Belt';
SELECT pg_temp.ok('a new price reaches the variant', (pg_temp.v('Leather Belt')).sell_price = 650);
SELECT pg_temp.ok('and is logged once, not twice',
  (SELECT count(*) = 1 AND bool_and(old_price = 500 AND new_price = 650 AND changed_by = :'ao'::uuid)
     FROM price_change WHERE product_id = (SELECT id FROM product WHERE name = 'Leather Belt')));
UPDATE product SET active = false WHERE name = 'Leather Belt';
SELECT pg_temp.ok('switching a product off switches its variant off', NOT (pg_temp.v('Leather Belt')).active);
SELECT pg_temp.saves('and on again', $q$UPDATE product SET active = true WHERE name = 'Leather Belt'$q$);
SELECT pg_temp.ok('the variant is on again', (pg_temp.v('Leather Belt')).active);
UPDATE variant SET reorder_level = 9, sku = 'BELT-1' WHERE id = (pg_temp.v('Leather Belt')).id;
UPDATE product SET sell_price = 700 WHERE name = 'Leather Belt';
SELECT pg_temp.ok('a price change leaves other settings made on the variant alone',
  (pg_temp.v('Leather Belt')).sell_price = 700 AND (pg_temp.v('Leather Belt')).reorder_level = 9
  AND (pg_temp.v('Leather Belt')).sku = 'BELT-1');
UPDATE product SET category = 'Belts' WHERE name = 'Leather Belt';
SELECT pg_temp.ok('a new typed category moves the link', pg_temp.cat('Leather Belt') = 'Belts');
UPDATE product SET category = ' belts' WHERE name = 'Leather Belt';
SELECT pg_temp.ok('retyping the same one creates nothing',
  pg_temp.cat('Leather Belt') = 'Belts' AND pg_temp.categories_of(:'sa') = 4);
UPDATE product SET category = '' WHERE name = 'Leather Belt';
SELECT pg_temp.ok('clearing it removes the link', pg_temp.cat('Leather Belt') IS NULL);

\echo ''
\echo '=== a category the caller chooses is respected ==='
INSERT INTO category (name, parent_id) SELECT 'Chains', id FROM category WHERE name = 'Accessories';
SELECT pg_temp.saves('(setup) a product given a nested category',
  $q$INSERT INTO product (name, category, sell_price, category_id)
       SELECT 'Gold Chain', 'Chains', 1500, id FROM category WHERE name = 'Chains'$q$);
SELECT pg_temp.ok('it keeps the nested category, and no top-level copy appears',
  (SELECT parent_id IS NOT NULL FROM category WHERE id = (SELECT category_id FROM product WHERE name = 'Gold Chain'))
  AND (SELECT count(*) FROM category WHERE name = 'Chains') = 1);
UPDATE product SET category = 'Chains', sell_price = 1600 WHERE name = 'Gold Chain';
SELECT pg_temp.ok('saving the same text again leaves the nested link',
  (SELECT parent_id IS NOT NULL FROM category WHERE id = (SELECT category_id FROM product WHERE name = 'Gold Chain')));

\echo ''
\echo '=== a product with several variants ==='
RESET ROLE;
INSERT INTO variant (shop_id, product_id, sell_price, active) SELECT shop_id, id, 777, false FROM product WHERE name = 'Silver Chain' AND shop_id = :'sa';
SET LOCAL ROLE gt_owner;
UPDATE product SET sell_price = 1555 WHERE name = 'Silver Chain';
SELECT pg_temp.ok('a product price change is copied to none of them',
  NOT EXISTS (SELECT 1 FROM variant v JOIN product p ON p.id = v.product_id WHERE p.name = 'Silver Chain' AND v.sell_price = 1555));

\echo ''
\echo '=== one shop cannot reach another ==='
SELECT set_config('app.staff_id', :'bo', true) AS acting_as \gset
SELECT pg_temp.saves('another shop uses the same category name',
  $q$INSERT INTO product (name, category, sell_price) VALUES ('B Belt', 'Accessories', 100)$q$);
RESET ROLE;
SELECT pg_temp.ok('and gets its own category, not this shop''s',
  (SELECT c.shop_id = :'sb'::uuid FROM product p JOIN category c ON c.id = p.category_id WHERE p.name = 'B Belt')
  AND pg_temp.categories_of(:'sb') = 1);

\echo ''
\echo '=== the importer''s way, and the rule that stays for good ==='
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT pg_temp.saves('the administrator adds a product, naming the shop',
  format($q$INSERT INTO product (shop_id, name, category, sell_price) VALUES (%L, 'Imported Socks', 'Socks', 200)$q$, :'sa'));
SELECT pg_temp.ok('it gets a variant and a category too',
  (pg_temp.v('Imported Socks')).sell_price = 200 AND pg_temp.cat('Imported Socks') = 'Socks');
ALTER TABLE product DISABLE TRIGGER product_default_variant;
SELECT pg_temp.expect_err('a product saved with no variant at all is refused',
  format($q$INSERT INTO product (shop_id, name, category, sell_price) VALUES (%L, 'Orphan', 'Other', 10)$q$, :'sa'), '23514');
ALTER TABLE product ENABLE TRIGGER product_default_variant;

ROLLBACK;

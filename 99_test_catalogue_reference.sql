-- ============================================================================
-- GentsThriftKe — brands, categories and collections (30_catalogue_reference.sql)
-- psql only, rolled back at the end. Self-contained: makes its own two shops, staff and
-- products, so it does not need any seed data.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_catalogue_reference.sql
-- Output lines starting FAIL are failures (CI greps for them).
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

\set sa 'f3000001-0000-4000-8000-000000000001'
\set sb 'f3000002-0000-4000-8000-000000000002'
\set ao 'f3100001-0000-4000-8000-000000000001'
\set aa 'f3100002-0000-4000-8000-000000000002'
\set bo 'f3100003-0000-4000-8000-000000000003'
\set pa 'f3200001-0000-4000-8000-000000000001'

INSERT INTO shop (id, name) VALUES (:'sa', 'Catalogue Shop A'), (:'sb', 'Catalogue Shop B');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'A Owner',     '254767000001', 'owner',     crypt('1234', gen_salt('bf')), :'sa', true),
  (:'aa', 'A Attendant', '254767000002', 'attendant', crypt('5678', gen_salt('bf')), :'sa', true),
  (:'bo', 'B Owner',     '254767000003', 'owner',     crypt('1234', gen_salt('bf')), :'sb', true);
INSERT INTO product (id, shop_id, name, category, sell_price) VALUES (:'pa', :'sa', 'Linen Shirt', 'Shirts', 1500);
-- what Shop B owns, to try to reach from Shop A
INSERT INTO brand      (id, shop_id, name) VALUES ('f3300001-0000-4000-8000-000000000001', :'sb', 'Adidas');
INSERT INTO category   (id, shop_id, name) VALUES ('f3300002-0000-4000-8000-000000000002', :'sb', 'Men');
INSERT INTO collection (id, shop_id, name) VALUES ('f3300003-0000-4000-8000-000000000003', :'sb', 'AW26');

\echo ''
\echo '=== the new tables are secured ==='
SELECT pg_temp.ok('row-level security is on for all three tables',
  (SELECT bool_and(relrowsecurity) AND count(*) = 3 FROM pg_class
    WHERE oid IN ('public.brand'::regclass, 'public.category'::regclass, 'public.collection'::regclass)));
-- Direct grants only. gt_app is a member of gt_owner and gt_attendant, and what reaches it
-- through that membership is decided by how the roles were granted (03_ and 05_), not here.
SELECT pg_temp.ok('nothing is granted directly to gt_app or to everyone',
  NOT EXISTS (
    SELECT 1 FROM pg_class c, aclexplode(c.relacl) a
     WHERE c.oid IN ('public.brand'::regclass, 'public.category'::regclass, 'public.collection'::regclass)
       AND a.grantee IN (0, 'gt_app'::regrole)));
SELECT pg_temp.ok('nobody in the app can delete from them',
  NOT has_table_privilege('gt_owner', 'public.brand', 'DELETE')
  AND NOT has_table_privilege('gt_owner', 'public.category', 'DELETE')
  AND NOT has_table_privilege('gt_owner', 'public.collection', 'DELETE'));
SELECT pg_temp.ok('the app roles cannot call the table-securing helper',
  NOT has_function_privilege('gt_owner', 'public.fn_apply_shop_rls(text,boolean,boolean,boolean)', 'EXECUTE')
  AND NOT has_function_privilege('gt_app', 'public.fn_apply_shop_rls(text,boolean,boolean,boolean)', 'EXECUTE'));

\echo ''
\echo '=== the owner manages the lists ==='
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SET LOCAL ROLE gt_owner;
INSERT INTO brand (name) VALUES ('Nike');
INSERT INTO category (name) VALUES ('Women');
INSERT INTO category (name, parent_id) SELECT 'Dresses', id FROM category WHERE name = 'Women';
INSERT INTO category (name, parent_id) SELECT 'Maxi', id FROM category WHERE name = 'Dresses';
INSERT INTO collection (name, starts_on, ends_on) VALUES ('SS26', '2026-03-01', '2026-08-31');
SELECT pg_temp.ok('creates a brand, a three-level category tree and a collection',
  (SELECT count(*) FROM brand) = 1 AND (SELECT count(*) FROM category) = 3 AND (SELECT count(*) FROM collection) = 1);
SELECT pg_temp.ok('the shop is filled in automatically',
  (SELECT shop_id FROM brand WHERE name = 'Nike') = :'sa'::uuid);
SELECT pg_temp.expect_err('brand names are unique ignoring case',
  $q$INSERT INTO brand (name) VALUES ('NIKE')$q$, '23505');
SELECT pg_temp.expect_err('a name with spare spaces is refused',
  $q$INSERT INTO brand (name) VALUES (' Puma ')$q$, '23514');
SELECT pg_temp.expect_err('two top-level categories cannot share a name',
  $q$INSERT INTO category (name) VALUES ('women')$q$, '23505');
SELECT pg_temp.expect_err('two sibling categories cannot share a name',
  $q$INSERT INTO category (name, parent_id) SELECT 'Dresses', id FROM category WHERE name = 'Women'$q$, '23505');
SELECT pg_temp.ok('the same name is allowed under a different parent',
  pg_temp.changed($q$INSERT INTO category (name, parent_id) SELECT 'Dresses', id FROM category WHERE name = 'Maxi'$q$) = 1);
SELECT pg_temp.expect_err('a category cannot be its own parent',
  $q$UPDATE category SET parent_id = id WHERE name = 'Women'$q$, '23514');
SELECT pg_temp.expect_err('a category cannot be moved under its own descendant',
  $q$UPDATE category SET parent_id = (SELECT id FROM category WHERE name = 'Maxi') WHERE name = 'Women'$q$, '23514');
SELECT pg_temp.expect_err('a collection cannot end before it starts',
  $q$INSERT INTO collection (name, starts_on, ends_on) VALUES ('Bad', '2026-09-01', '2026-03-01')$q$, '23514');
SELECT pg_temp.ok('links a product to its own brand, category and collection',
  pg_temp.changed(format($q$UPDATE product SET
      brand_id      = (SELECT id FROM brand WHERE name = 'Nike'),
      category_id   = (SELECT id FROM category WHERE name = 'Maxi'),
      collection_id = (SELECT id FROM collection WHERE name = 'SS26') WHERE id = %L$q$, :'pa')) = 1);
SELECT pg_temp.ok('the old category text is left as it was',
  (SELECT category FROM product WHERE id = :'pa') = 'Shirts');

\echo ''
\echo '=== one shop cannot reach another ==='
SELECT pg_temp.ok('the owner does not see the other shop''s rows',
  (SELECT count(*) FROM brand WHERE name = 'Adidas') = 0
  AND (SELECT count(*) FROM category WHERE name = 'Men') = 0
  AND (SELECT count(*) FROM collection WHERE name = 'AW26') = 0);
SELECT pg_temp.expect_err('the owner cannot create a row for the other shop',
  format($q$INSERT INTO brand (shop_id, name) VALUES (%L, 'Planted')$q$, :'sb'), '42501');
SELECT pg_temp.ok('the owner cannot change the other shop''s rows',
  pg_temp.changed($q$UPDATE brand SET name = 'Taken' WHERE id = 'f3300001-0000-4000-8000-000000000001'$q$) = 0);
SELECT pg_temp.expect_err('a category cannot sit under another shop''s category',
  $q$INSERT INTO category (name, parent_id) VALUES ('Sneaky', 'f3300002-0000-4000-8000-000000000002')$q$, '23503');
RESET ROLE;
-- as the administrator, who bypasses row-level security: the foreign keys still refuse
SELECT pg_temp.expect_err('a product cannot use another shop''s brand',
  format($q$UPDATE product SET brand_id = 'f3300001-0000-4000-8000-000000000001' WHERE id = %L$q$, :'pa'), '23503');
SELECT pg_temp.expect_err('a product cannot use another shop''s category',
  format($q$UPDATE product SET category_id = 'f3300002-0000-4000-8000-000000000002' WHERE id = %L$q$, :'pa'), '23503');
SELECT pg_temp.expect_err('a product cannot use another shop''s collection',
  format($q$UPDATE product SET collection_id = 'f3300003-0000-4000-8000-000000000003' WHERE id = %L$q$, :'pa'), '23503');

\echo ''
\echo '=== the attendant may look, not touch ==='
SELECT set_config('app.staff_id', :'aa', true) AS acting_as \gset
SET LOCAL ROLE gt_attendant;
SELECT pg_temp.ok('reads their own shop''s brands, categories and collections only',
  (SELECT count(*) FROM brand) = 1 AND (SELECT count(*) FROM category) = 4 AND (SELECT count(*) FROM collection) = 1);
SELECT pg_temp.expect_err('cannot create a brand',
  $q$INSERT INTO brand (name) VALUES ('Puma')$q$, '42501');
SELECT pg_temp.expect_err('cannot rename a category',
  $q$UPDATE category SET name = 'Changed' WHERE name = 'Women'$q$, '42501');
RESET ROLE;

ROLLBACK;

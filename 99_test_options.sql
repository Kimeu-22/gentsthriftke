-- ============================================================================
-- GentsThriftKe — option types and values, such as size and colour (31_options.sql)
-- psql only, rolled back at the end. Self-contained: makes its own two shops, staff and
-- products, so it does not need any seed data.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_options.sql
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
-- declare that a product uses an option type, looked up by name among the rows the caller can see
CREATE OR REPLACE FUNCTION pg_temp.uses(p_product uuid, p_type text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT format('INSERT INTO product_option (product_id, option_type_id, kind) SELECT %L, id, kind FROM option_type WHERE name = %L', p_product, p_type);
$$;

\set sa 'f4000001-0000-4000-8000-000000000001'
\set sb 'f4000002-0000-4000-8000-000000000002'
\set ao 'f4100001-0000-4000-8000-000000000001'
\set aa 'f4100002-0000-4000-8000-000000000002'
\set bo 'f4100003-0000-4000-8000-000000000003'
\set pa 'f4200001-0000-4000-8000-000000000001'
\set pb 'f4200002-0000-4000-8000-000000000002'
\set tb 'f4300001-0000-4000-8000-000000000001'
\set pc 'f4200003-0000-4000-8000-000000000003'

INSERT INTO shop (id, name) VALUES (:'sa', 'Options Shop A'), (:'sb', 'Options Shop B');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'A Owner',     '254768000001', 'owner',     crypt('1234', gen_salt('bf')), :'sa', true),
  (:'aa', 'A Attendant', '254768000002', 'attendant', crypt('5678', gen_salt('bf')), :'sa', true),
  (:'bo', 'B Owner',     '254768000003', 'owner',     crypt('1234', gen_salt('bf')), :'sb', true);
INSERT INTO product (id, shop_id, name, category, sell_price) VALUES
  (:'pa', :'sa', 'Crew T-Shirt', 'Shirts', 800),
  (:'pb', :'sb', 'Other Shirt',  'Shirts', 900);
-- what Shop B owns, to try to reach from Shop A
INSERT INTO option_type (id, shop_id, name, kind) VALUES (:'tb', :'sb', 'B Sizes', 'size');

\echo ''
\echo '=== the new tables are secured ==='
SELECT pg_temp.ok('row-level security is on for all three tables',
  (SELECT bool_and(relrowsecurity) AND count(*) = 3 FROM pg_class
    WHERE oid IN ('public.option_type'::regclass, 'public.option_value'::regclass, 'public.product_option'::regclass)));
SELECT pg_temp.ok('nothing is granted directly to gt_app or to everyone',
  NOT EXISTS (
    SELECT 1 FROM pg_class c, aclexplode(c.relacl) a
     WHERE c.oid IN ('public.option_type'::regclass, 'public.option_value'::regclass, 'public.product_option'::regclass)
       AND a.grantee IN (0, 'gt_app'::regrole)));
SELECT pg_temp.ok('nobody in the app can delete from them',
  NOT has_table_privilege('gt_owner', 'public.option_type', 'DELETE')
  AND NOT has_table_privilege('gt_owner', 'public.option_value', 'DELETE')
  AND NOT has_table_privilege('gt_owner', 'public.product_option', 'DELETE'));
SELECT pg_temp.ok('the app roles cannot call the starter-options function',
  NOT has_function_privilege('gt_owner',     'public.fn_seed_standard_options(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('gt_attendant', 'public.fn_seed_standard_options(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('gt_app',       'public.fn_seed_standard_options(uuid)', 'EXECUTE'));

\echo ''
\echo '=== starter options (run by the administrator when a boutique joins) ==='
SELECT pg_temp.ok('a new shop gets 47 values', fn_seed_standard_options(:'sa') = 47);
SELECT pg_temp.ok('in 4 size systems and 1 colour list',
  (SELECT count(*) FILTER (WHERE kind = 'size') = 4 AND count(*) FILTER (WHERE kind = 'colour') = 1 AND count(*) = 5
     FROM option_type WHERE shop_id = :'sa'));
SELECT pg_temp.ok('running it again adds nothing', fn_seed_standard_options(:'sa') = 0);
SELECT pg_temp.ok('the other shop is not given anything',
  (SELECT count(*) FROM option_type WHERE shop_id = :'sb') = 1
  AND (SELECT count(*) FROM option_value WHERE shop_id = :'sb') = 0);
SELECT pg_temp.ok('letter sizes keep their order, XS first and XXXL last',
  (SELECT string_agg(v.label, ',' ORDER BY v.position) FROM option_value v JOIN option_type t ON t.id = v.option_type_id
    WHERE t.shop_id = :'sa' AND t.name = 'Size (letters)') = 'XS,S,M,L,XL,XXL,XXXL');

\echo ''
\echo '=== the owner manages options ==='
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SET LOCAL ROLE gt_owner;
SELECT pg_temp.ok('adds their own option types',
  pg_temp.changed($q$INSERT INTO option_type (name, kind) VALUES ('Fit', 'other'), ('Length', 'other')$q$) = 2);
-- a separate statement: rows added by a function are not visible inside the statement that called it
SELECT pg_temp.ok('the shop is filled in automatically',
  (SELECT count(*) = 2 AND bool_and(shop_id = :'sa'::uuid) FROM option_type WHERE name IN ('Fit', 'Length')));
SELECT pg_temp.expect_err('option names are unique ignoring case',
  $q$INSERT INTO option_type (name) VALUES ('fit')$q$, '23505');
SELECT pg_temp.expect_err('a kind must be size, colour or other',
  $q$INSERT INTO option_type (name, kind) VALUES ('Fabric', 'material')$q$, '23514');
SELECT pg_temp.expect_err('a value is unique within its option, ignoring case',
  $q$INSERT INTO option_value (option_type_id, label) SELECT id, 'm' FROM option_type WHERE name = 'Size (letters)'$q$, '23505');
SELECT pg_temp.ok('the same label is allowed under another option',
  pg_temp.changed($q$INSERT INTO option_value (option_type_id, label) SELECT id, 'M' FROM option_type WHERE name = 'Length'$q$) = 1);
SELECT pg_temp.expect_err('a label with spare spaces is refused',
  $q$INSERT INTO option_value (option_type_id, label) SELECT id, ' Slim' FROM option_type WHERE name = 'Fit'$q$, '23514');
SELECT pg_temp.expect_err('a colour chip must be a hex colour',
  $q$UPDATE option_value SET swatch = 'red' WHERE label = 'Red'$q$, '23514');
SELECT pg_temp.ok('a valid colour chip is accepted',
  pg_temp.changed($q$UPDATE option_value SET swatch = '#C0392B' WHERE label = 'Red'$q$) = 1);

\echo ''
\echo '=== which options a product uses ==='
SELECT pg_temp.ok('a product can use one size system and one colour list',
  pg_temp.changed(pg_temp.uses(:'pa', 'Size (letters)')) = 1 AND pg_temp.changed(pg_temp.uses(:'pa', 'Colour')) = 1);
SELECT pg_temp.expect_err('it cannot use two size systems',
  pg_temp.uses(:'pa', 'Size (UK numeric)'), '23505');
INSERT INTO option_type (name, kind) VALUES ('Second colour', 'colour');
SELECT pg_temp.expect_err('it cannot use two colour lists',
  pg_temp.uses(:'pa', 'Second colour'), '23505');
SELECT pg_temp.ok('it can use several other options',
  pg_temp.changed(pg_temp.uses(:'pa', 'Fit')) = 1 AND pg_temp.changed(pg_temp.uses(:'pa', 'Length')) = 1);
SELECT pg_temp.expect_err('the kind recorded on a product must match the option',
  format($q$INSERT INTO product_option (product_id, option_type_id, kind)
            SELECT %L, id, 'other' FROM option_type WHERE name = 'Waist (inches)'$q$, :'pa'), '23503');
SELECT pg_temp.expect_err('an option in use cannot change its kind',
  $q$UPDATE option_type SET kind = 'other' WHERE name = 'Colour'$q$, '23503');

\echo ''
\echo '=== one shop cannot reach another ==='
SELECT pg_temp.ok('the owner does not see the other shop''s options',
  (SELECT count(*) FROM option_type WHERE name = 'B Sizes') = 0);
SELECT pg_temp.expect_err('the owner cannot create an option for the other shop',
  format($q$INSERT INTO option_type (shop_id, name) VALUES (%L, 'Planted')$q$, :'sb'), '42501');
SELECT pg_temp.ok('the owner cannot change the other shop''s option',
  pg_temp.changed(format($q$UPDATE option_type SET name = 'Taken' WHERE id = %L$q$, :'tb')) = 0);
SELECT pg_temp.expect_err('a value cannot hang under another shop''s option',
  format($q$INSERT INTO option_value (option_type_id, label) VALUES (%L, 'XXXXL')$q$, :'tb'), '23503');
SELECT pg_temp.expect_err('another shop''s product cannot be given options',
  pg_temp.uses(:'pb', 'Fit'), '23503');
RESET ROLE;
-- as the administrator, who bypasses row-level security: the foreign keys still refuse.
-- A product with no options yet, so the one-size-system rule cannot be what stops it.
INSERT INTO product (id, shop_id, name, category, sell_price) VALUES (:'pc', :'sa', 'Plain Cap', 'Hats', 300);
SELECT pg_temp.expect_err('a product cannot use another shop''s option, even for the administrator',
  format($q$INSERT INTO product_option (shop_id, product_id, option_type_id, kind) VALUES (%L, %L, %L, 'size')$q$, :'sa', :'pc', :'tb'), '23503');

\echo ''
\echo '=== the attendant may look, not touch ==='
SELECT set_config('app.staff_id', :'aa', true) AS acting_as \gset
SET LOCAL ROLE gt_attendant;
SELECT pg_temp.ok('reads their own shop''s options only',
  (SELECT count(*) FROM option_type) = 8 AND (SELECT count(*) FROM option_value) = 48
  AND (SELECT count(*) FROM product_option) = 4);
SELECT pg_temp.expect_err('cannot add a value',
  $q$INSERT INTO option_value (option_type_id, label) SELECT id, 'Tall' FROM option_type WHERE name = 'Length'$q$, '42501');
SELECT pg_temp.expect_err('cannot rename an option',
  $q$UPDATE option_type SET name = 'Changed' WHERE name = 'Fit'$q$, '42501');
RESET ROLE;

ROLLBACK;

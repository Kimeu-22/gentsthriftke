-- ============================================================================
-- GentsThriftKe — branches and the safety-net fill rules (35_locations.sql)
-- psql only, rolled back at the end. Self-contained: makes its own shops, staff and
-- products, so it does not need any seed data.
-- Run against a THROWAWAY or UAT database only:
--   psql "$ADMIN_DATABASE_URL" -v ON_ERROR_STOP=1 -f 99_test_locations.sql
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
-- how many rows a statement changed, for "it ran but touched nothing" checks
CREATE OR REPLACE FUNCTION pg_temp.changed(stmt text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN EXECUTE stmt; GET DIAGNOSTICS n = ROW_COUNT; RETURN n; END $$;
-- Some rules are checked when a save is committed. These two run the statements, then force
-- those checks, which is what COMMIT would do.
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
-- one item sold through today's unchanged sale function, called the way the phone calls it
CREATE OR REPLACE FUNCTION pg_temp.sell(p_key uuid, p_staff uuid, p_product uuid) RETURNS uuid
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('app.staff_id', p_staff::text, true);
  RETURN sp_record_sale(p_key, p_staff,
    jsonb_build_array(jsonb_build_object('product_id', p_product, 'qty', 1, 'unit_price', 1000)), '[]'::jsonb);
END $$;
-- the branch name on a row
CREATE OR REPLACE FUNCTION pg_temp.branch(p_location uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT name FROM location WHERE id = p_location;
$$;
-- "Main:1 Westlands:-1": what one sale did to stock, branch by branch
CREATE OR REPLACE FUNCTION pg_temp.moved(p_sale uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT string_agg(name || ':' || qty, ' ' ORDER BY name) FROM (
    SELECT COALESCE(l.name, '(none)') AS name, sum(m.qty_delta) AS qty
      FROM stock_movement m LEFT JOIN location l ON l.id = m.location_id
     WHERE m.sale_id = p_sale GROUP BY 1) x;
$$;

\set sa 'f7000001-0000-4000-8000-000000000001'
\set sb 'f7000002-0000-4000-8000-000000000002'
\set sc 'f7000003-0000-4000-8000-000000000003'
\set ao 'f7100001-0000-4000-8000-000000000001'
\set aa 'f7100002-0000-4000-8000-000000000002'
\set bo 'f7100003-0000-4000-8000-000000000003'
\set tee 'f7200001-0000-4000-8000-000000000001'
\set cap 'f7200002-0000-4000-8000-000000000002'
\set pb  'f7200009-0000-4000-8000-000000000009'
\set west 'f7300001-0000-4000-8000-000000000001'

INSERT INTO shop (id, name) VALUES (:'sa', 'Branch Shop A'), (:'sb', 'Branch Shop B');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'ao', 'A Owner',     '254767000001', 'owner',     crypt('1234', gen_salt('bf')), :'sa', true),
  (:'aa', 'A Attendant', '254767000002', 'attendant', crypt('5678', gen_salt('bf')), :'sa', true),
  (:'bo', 'B Owner',     '254767000003', 'owner',     crypt('1234', gen_salt('bf')), :'sb', true);
INSERT INTO product (id, shop_id, name, category, sell_price) VALUES
  (:'tee', :'sa', 'Branch Tee',  'Shirts', 1000),
  (:'cap', :'sa', 'Branch Cap',  'Hats',   1000),
  (:'pb',  :'sb', 'Other Shirt', 'Shirts', 1000);
INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id)
  VALUES (:'tee', 20, 400, 'delivery', :'ao', :'sa'), (:'cap', 20, 100, 'delivery', :'ao', :'sa');

\echo ''
\echo '=== every shop has one default branch ==='
SELECT pg_temp.ok('every shop has exactly one open default branch',
  NOT EXISTS (SELECT 1 FROM shop s WHERE (SELECT count(*) FROM location l WHERE l.shop_id = s.id AND l.is_default AND l.active) <> 1));
SELECT pg_temp.ok('a new shop gets a default branch called Main',
  (SELECT count(*) = 1 AND bool_and(name = 'Main' AND is_default AND active) FROM location WHERE shop_id = :'sa'));
SELECT pg_temp.saves('the new shops pass the commit-time check', 'SELECT 1');
SELECT pg_temp.expect_err('a shop cannot have two default branches',
  format('INSERT INTO location (shop_id, name, is_default) VALUES (%L, %L, true)', :'sa', 'Second'), '23505');
SELECT pg_temp.expect_err('the default branch cannot be switched off',
  format('UPDATE location SET active = false WHERE shop_id = %L AND is_default', :'sa'), '23514');
SELECT pg_temp.refused_at_save('a shop cannot be left without a default branch',
  format('UPDATE location SET is_default = false WHERE shop_id = %L AND is_default', :'sa'), '23514');
-- an empty shop: nothing points at its branch, so only the rules below can stop these
INSERT INTO shop (id, name) VALUES (:'sc', 'Branch Shop C');
SELECT pg_temp.saves('the empty shop saves', 'SELECT 1');
SELECT pg_temp.refused_at_save('the default branch cannot be deleted, even by the database owner',
  format('DELETE FROM location WHERE shop_id = %L AND is_default', :'sc'), '23514');
SELECT pg_temp.refused_at_save('a branch cannot be moved to another shop, even by the database owner',
  format('UPDATE location SET shop_id = %L, is_default = false, name = %L WHERE shop_id = %L', :'sb', 'Moved', :'sc'), '23514');
SELECT pg_temp.saves('an empty shop can still be removed together with its branch',
  format('DELETE FROM location WHERE shop_id = %L; DELETE FROM shop WHERE id = %L', :'sc', :'sc'));

\echo ''
\echo '=== who can see and change branches ==='
SELECT pg_temp.ok('row-level security is on, and nothing is granted to gt_app or to everyone',
  (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.location'::regclass)
  AND NOT EXISTS (SELECT 1 FROM pg_class c, aclexplode(c.relacl) a
                   WHERE c.oid = 'public.location'::regclass AND a.grantee IN (0, 'gt_app'::regrole)));
SELECT pg_temp.ok('nobody in the app can delete a branch, and an attendant cannot change one',
  NOT has_table_privilege('gt_owner', 'public.location', 'DELETE')
  AND NOT has_table_privilege('gt_attendant', 'public.location', 'INSERT, UPDATE, DELETE'));
SELECT pg_temp.ok('an attendant cannot choose their own home branch',
  NOT has_column_privilege('gt_attendant', 'public.staff', 'location_id', 'UPDATE'));
SELECT pg_temp.ok('the new trigger functions are not open to everyone',
  NOT EXISTS (
    SELECT 1 FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     WHERE p.oid IN ('public.trg_shop_default_location()'::regprocedure, 'public.trg_location_default_present()'::regprocedure,
                     'public.trg_location_no_move()'::regprocedure, 'public.trg_fill_location()'::regprocedure,
                     'public.trg_fill_variant()'::regprocedure)
       AND a.grantee = 0));

SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SET LOCAL ROLE gt_owner;
INSERT INTO location (id, name, kind) VALUES (:'west', 'Westlands', 'store');
SELECT pg_temp.ok('an owner can add a branch, and sees only their own shop''s branches',
  (SELECT count(*) = 2 AND bool_and(shop_id = :'sa'::uuid) FROM location));
SELECT pg_temp.expect_err('a branch name is used once per shop, whatever the capitals',
  $$INSERT INTO location (name) VALUES ('WESTLANDS')$$, '23505');
SELECT pg_temp.expect_err('an owner cannot add a branch to another shop',
  format('INSERT INTO location (shop_id, name) VALUES (%L, %L)', :'sb', 'Intruder'), '42501');
SELECT pg_temp.saves('an owner can move the default to another branch in one save',
  format('UPDATE location SET is_default = false WHERE is_default; UPDATE location SET is_default = true WHERE id = %L', :'west'));
SELECT pg_temp.saves('and move it back',
  format('UPDATE location SET is_default = false WHERE is_default; UPDATE location SET is_default = true WHERE name = %L', 'Main'));
RESET ROLE;
SELECT pg_temp.ok('branch changes are written to the audit log, under the right shop',
  EXISTS (SELECT 1 FROM audit_log WHERE table_name = 'location' AND row_id = :'west' AND action = 'INSERT'
             AND shop_id = :'sa'::uuid AND actor = :'ao'::uuid));
SELECT pg_temp.expect_err('a sale cannot be recorded at another shop''s branch',
  format('INSERT INTO sale (client_uuid, staff_id, shop_id, location_id) SELECT gen_random_uuid(), %L, %L, id FROM location WHERE shop_id = %L', :'ao', :'sa', :'sb'), '23503');
SELECT pg_temp.expect_err('a person''s home branch cannot belong to another shop',
  format('UPDATE staff SET location_id = (SELECT id FROM location WHERE shop_id = %L LIMIT 1) WHERE id = %L', :'sb', :'aa'), '23503');

\echo ''
\echo '=== nobody has a home branch yet: everything lands on the default, with no change to the app ==='
SELECT pg_temp.sell('f7400001-0000-4000-8000-000000000001', :'aa', :'tee') AS s_plain \gset
SELECT pg_temp.ok('the unchanged sale function works and the sale is at the default branch',
  pg_temp.branch((SELECT location_id FROM sale WHERE id = :'s_plain')) = 'Main');
SELECT pg_temp.ok('its line and stock movement get the product''s only variant',
  (SELECT variant_id FROM sale_line WHERE sale_id = :'s_plain') = (SELECT id FROM variant WHERE product_id = :'tee')
  AND (SELECT variant_id FROM stock_movement WHERE sale_id = :'s_plain') = (SELECT id FROM variant WHERE product_id = :'tee'));
SELECT pg_temp.ok('the movement is at the same branch as the sale', pg_temp.moved(:'s_plain') = 'Main:-1');

\echo ''
\echo '=== the attendant now works at Westlands ==='
UPDATE staff SET location_id = :'west' WHERE id = :'aa';
SELECT pg_temp.sell('f7400002-0000-4000-8000-000000000002', :'aa', :'tee') AS s_west \gset
SELECT pg_temp.ok('their sale and its stock movement are at Westlands',
  pg_temp.branch((SELECT location_id FROM sale WHERE id = :'s_west')) = 'Westlands' AND pg_temp.moved(:'s_west') = 'Westlands:-1');
INSERT INTO shift (staff_id, shop_id, opening_float) VALUES (:'aa', :'sa', 2000);
SELECT pg_temp.ok('their shift is at Westlands',
  pg_temp.branch((SELECT location_id FROM shift WHERE staff_id = :'aa' AND closed_at IS NULL)) = 'Westlands');
SELECT set_config('app.staff_id', :'aa', true) AS acting_as \gset
SELECT sp_record_cash_out('f7500001-0000-4000-8000-000000000001', 100, 'bank_drop') AS co \gset
SELECT pg_temp.ok('their cash-out is at Westlands',
  pg_temp.branch((SELECT location_id FROM cash_out WHERE id = :'co')) = 'Westlands');
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT sp_receive_stock('f7600001-0000-4000-8000-000000000001', :'tee', 2, 400, :'ao') AS rcv \gset
SELECT pg_temp.ok('stock the owner receives, with no home branch, goes to the default',
  pg_temp.branch((SELECT location_id FROM stock_movement WHERE id = :'rcv')) = 'Main');

\echo ''
\echo '=== write-offs ==='
SET LOCAL ROLE gt_owner;
INSERT INTO stock_movement (client_uuid, product_id, qty_delta, reason, staff_id, note)
  VALUES ('f7600002-0000-4000-8000-000000000002', :'tee', -1, 'write_off', :'ao', 'torn');
RESET ROLE;
SELECT pg_temp.ok('the owner''s direct write-off, as the app saves it, gets a variant and a branch',
  (SELECT variant_id IS NOT NULL AND pg_temp.branch(location_id) = 'Main'
     FROM stock_movement WHERE client_uuid = 'f7600002-0000-4000-8000-000000000002'));
SELECT set_config('app.staff_id', :'aa', true) AS acting_as \gset
SET LOCAL ROLE gt_attendant;
SELECT sp_request_writeoff('f7600003-0000-4000-8000-000000000003', :'aa', :'tee', 1, 'stained') AS wr \gset
RESET ROLE;
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SET LOCAL ROLE gt_owner;
SELECT sp_decide_writeoff(:'wr', :'ao', true, 'ok') AS decided \gset
RESET ROLE;
SELECT pg_temp.ok('an approved write-off comes off the branch of the person who asked, not the approver''s',
  (SELECT w.variant_id IS NOT NULL AND m.variant_id = w.variant_id AND pg_temp.branch(m.location_id) = 'Westlands'
     FROM writeoff_request w JOIN stock_movement m ON m.id = w.movement_id WHERE w.id = :'wr'));

\echo ''
\echo '=== voiding puts the stock back where it came from ==='
SELECT pg_temp.sell('f7400003-0000-4000-8000-000000000003', :'aa', :'tee') AS s_void \gset
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT sp_void_sale(:'s_void', :'ao', 'wrong item') AS voided \gset
SELECT pg_temp.ok('the owner voids a Westlands sale: Westlands nets to zero, nothing appears at Main',
  pg_temp.moved(:'s_void') = 'Westlands:0');
SELECT pg_temp.ok('the returned stock keeps the variant that was sold',
  (SELECT count(*) = 2 AND count(DISTINCT variant_id) = 1 AND count(variant_id) = 2 FROM stock_movement WHERE sale_id = :'s_void'));

-- a sale from before this file has no branch; it must come back to the default, not to wherever the voider sits
SELECT pg_temp.sell('f7400004-0000-4000-8000-000000000004', :'aa', :'tee') AS s_old \gset
UPDATE sale SET location_id = NULL WHERE id = :'s_old';
UPDATE staff SET location_id = :'west' WHERE id = :'ao';
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT sp_void_sale(:'s_old', :'ao', 'old sale') AS voided \gset
SELECT pg_temp.ok('voiding a sale that has no branch returns the stock to the default',
  pg_temp.branch((SELECT location_id FROM stock_movement WHERE sale_id = :'s_old' AND reason = 'sale_void')) = 'Main');
UPDATE staff SET location_id = NULL WHERE id = :'ao';

\echo ''
\echo '=== Westlands closes while it is still the attendant''s home branch ==='
SELECT pg_temp.sell('f7400005-0000-4000-8000-000000000005', :'aa', :'tee') AS s_closing \gset
UPDATE location SET active = false WHERE id = :'west';
SELECT pg_temp.sell('f7400006-0000-4000-8000-000000000006', :'aa', :'tee') AS s_after \gset
SELECT pg_temp.ok('a new sale goes to the default, not to the closed branch',
  pg_temp.branch((SELECT location_id FROM sale WHERE id = :'s_after')) = 'Main' AND pg_temp.moved(:'s_after') = 'Main:-1');
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT sp_void_sale(:'s_closing', :'ao', 'after closing') AS voided \gset
SELECT pg_temp.ok('an earlier sale still returns its stock to the branch that sold it',
  pg_temp.moved(:'s_closing') = 'Westlands:0');

\echo ''
\echo '=== a product with more than one variant ==='
SELECT pg_temp.sell('f7400007-0000-4000-8000-000000000007', :'aa', :'cap') AS s_cap \gset
SELECT id AS cap_sold FROM variant WHERE product_id = :'cap' \gset
-- a second variant, switched off, so it does not collide with the first one
INSERT INTO variant (shop_id, product_id, sell_price, active) VALUES (:'sa', :'cap', 1200, false);
SELECT pg_temp.saves('the second variant saves', 'SELECT 1');
SELECT set_config('app.staff_id', :'ao', true) AS acting_as \gset
SELECT pg_temp.saves('a sale made before the second variant existed can still be voided',
  format('SELECT sp_void_sale(%L, %L, %L)', :'s_cap', :'ao', 'changed mind'));
SELECT pg_temp.ok('and the stock comes back as the variant that was sold',
  (SELECT variant_id FROM stock_movement WHERE sale_id = :'s_cap' AND reason = 'sale_void') = :'cap_sold'::uuid);
SELECT pg_temp.expect_err('a new sale that does not say which variant is refused, never guessed',
  format('SELECT pg_temp.sell(%L, %L, %L)', 'f7400008-0000-4000-8000-000000000008', :'aa', :'cap'), '23514');
SELECT pg_temp.expect_err('so is a stock delivery that does not say which',
  format('INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id) VALUES (%L, 1, 100, %L, %L, %L)', :'cap', 'delivery', :'ao', :'sa'), '23514');
SELECT pg_temp.saves('a delivery that names the variant is accepted',
  format('INSERT INTO stock_movement (product_id, variant_id, qty_delta, unit_cost, reason, staff_id, shop_id) VALUES (%L, %L, 1, 100, %L, %L, %L)', :'cap', :'cap_sold', 'delivery', :'ao', :'sa'));
SELECT pg_temp.expect_err('a variant of another product is refused',
  format('INSERT INTO stock_movement (product_id, variant_id, qty_delta, unit_cost, reason, staff_id, shop_id) SELECT %L, id, 1, 100, %L, %L, %L FROM variant WHERE product_id = %L', :'tee', 'delivery', :'ao', :'sa', :'cap'), '23503');
SELECT pg_temp.saves('a branch named by the caller is kept',
  format('INSERT INTO stock_movement (product_id, location_id, qty_delta, unit_cost, reason, staff_id, shop_id, note) SELECT %L, id, 1, 400, %L, %L, %L, %L FROM location WHERE shop_id = %L AND is_default', :'tee', 'delivery', :'aa', :'sa', 'named branch', :'sa'));
SELECT pg_temp.ok('and it is the one that was named',
  pg_temp.branch((SELECT location_id FROM stock_movement WHERE note = 'named branch')) = 'Main');

SELECT pg_temp.saves('everything above passes the commit-time checks', 'SELECT 1');

ROLLBACK;

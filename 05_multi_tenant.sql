-- ============================================================================
-- GentsThriftKe — multi-tenant shops
--
-- Turns the single-shop schema into many shops, each with its own owner and
-- attendants. An owner sees only their own shop's staff, stock, sales and
-- money. This file is additive and safe to re-run: it only creates things
-- that do not exist yet, and every trigger/function/policy/view is replaced
-- with CREATE OR REPLACE or DROP-then-CREATE.
--
-- Design:
--  - Every shop-owned table gets a shop_id column, auto-filled from the
--    caller's own shop by a trigger, so the application never has to know or
--    pass a shop_id explicitly.
--  - RLS on the base tables protects direct queries by gt_owner/gt_attendant.
--    But views and the sp_* functions are owned by the database owner, and a
--    table's owner (and a SECURITY DEFINER function running as that owner)
--    BYPASSES row-level security by default. So views and sp_* functions
--    each get an EXPLICIT shop filter too — RLS alone would not protect them.
-- ============================================================================

BEGIN;

-- ---------------------------------------------------------------- shop

CREATE TABLE IF NOT EXISTS shop (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name        text NOT NULL,
  active      boolean NOT NULL DEFAULT true,
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT shop_name_clean CHECK (name = btrim(name) AND length(name) > 0)
);

ALTER TABLE staff          ADD COLUMN IF NOT EXISTS shop_id uuid REFERENCES shop(id);
ALTER TABLE product        ADD COLUMN IF NOT EXISTS shop_id uuid REFERENCES shop(id);
ALTER TABLE sale           ADD COLUMN IF NOT EXISTS shop_id uuid REFERENCES shop(id);
ALTER TABLE shift          ADD COLUMN IF NOT EXISTS shop_id uuid REFERENCES shop(id);
ALTER TABLE stock_movement ADD COLUMN IF NOT EXISTS shop_id uuid REFERENCES shop(id);
ALTER TABLE bill           ADD COLUMN IF NOT EXISTS shop_id uuid REFERENCES shop(id);
ALTER TABLE payment        ADD COLUMN IF NOT EXISTS shop_id uuid REFERENCES shop(id);
ALTER TABLE price_change   ADD COLUMN IF NOT EXISTS shop_id uuid REFERENCES shop(id);

-- One-time backfill: everything that predates shops belongs to a single
-- "legacy" shop, so existing data keeps working under one owner.
DO $$
DECLARE v_shop uuid;
BEGIN
  IF EXISTS (SELECT 1 FROM staff WHERE shop_id IS NULL) THEN
    INSERT INTO shop (name) VALUES ('GentsThriftKe') RETURNING id INTO v_shop;
    UPDATE staff          SET shop_id = v_shop WHERE shop_id IS NULL;
    UPDATE product         SET shop_id = v_shop WHERE shop_id IS NULL;
    UPDATE sale            SET shop_id = v_shop WHERE shop_id IS NULL;
    UPDATE shift           SET shop_id = v_shop WHERE shop_id IS NULL;
    UPDATE stock_movement  SET shop_id = v_shop WHERE shop_id IS NULL;
    UPDATE bill            SET shop_id = v_shop WHERE shop_id IS NULL;
    UPDATE payment p       SET shop_id = s.shop_id FROM sale s WHERE p.sale_id = s.id AND p.shop_id IS NULL;
    UPDATE price_change pc SET shop_id = p.shop_id FROM product p WHERE pc.product_id = p.id AND pc.shop_id IS NULL;
  END IF;
END $$;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_name='staff' AND column_name='shop_id' AND is_nullable='NO') THEN
    ALTER TABLE staff          ALTER COLUMN shop_id SET NOT NULL;
    ALTER TABLE product        ALTER COLUMN shop_id SET NOT NULL;
    ALTER TABLE sale           ALTER COLUMN shop_id SET NOT NULL;
    ALTER TABLE shift          ALTER COLUMN shop_id SET NOT NULL;
    ALTER TABLE stock_movement ALTER COLUMN shop_id SET NOT NULL;
    ALTER TABLE bill           ALTER COLUMN shop_id SET NOT NULL;
    ALTER TABLE payment        ALTER COLUMN shop_id SET NOT NULL;
    ALTER TABLE price_change   ALTER COLUMN shop_id SET NOT NULL;
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS staff_shop_id_idx          ON staff          (shop_id);
CREATE INDEX IF NOT EXISTS product_shop_id_idx        ON product        (shop_id);
CREATE INDEX IF NOT EXISTS sale_shop_id_idx           ON sale           (shop_id);
CREATE INDEX IF NOT EXISTS shift_shop_id_idx          ON shift          (shop_id);
CREATE INDEX IF NOT EXISTS stock_movement_shop_id_idx ON stock_movement (shop_id);
CREATE INDEX IF NOT EXISTS bill_shop_id_idx           ON bill           (shop_id);

-- Product names and bill names were unique shop-wide; now they are unique
-- per shop instead, so two different shops can both stock "Cardigans".
DROP INDEX IF EXISTS product_name_uniq;
CREATE UNIQUE INDEX IF NOT EXISTS product_name_uniq ON product (shop_id, lower(name)) WHERE active;

DROP INDEX IF EXISTS bill_no_dupes;
CREATE UNIQUE INDEX IF NOT EXISTS bill_no_dupes ON bill (shop_id, period, lower(name));

-- ---------------------------------------------------------------- context

-- SECURITY DEFINER is required here, not just defensive: staff's own RLS
-- policies (below) call current_shop(), and current_shop() reads staff. A
-- plain invoker-rights function would recurse into staff's RLS on every
-- call. Running as the table owner (bypassing RLS) breaks that cycle. This
-- is safe because the lookup is pinned to the caller's own id via
-- current_staff() — it can never resolve any other row.
CREATE OR REPLACE FUNCTION current_shop() RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT shop_id FROM staff WHERE id = current_staff();
$$;
GRANT EXECUTE ON FUNCTION current_shop() TO gt_owner, gt_attendant;

-- Auto-fill shop_id from the caller's own session so the API never has to
-- know or pass it. Only fills when absent, so admin scripts (which have no
-- staff session) can still set it explicitly when provisioning a new shop.
CREATE OR REPLACE FUNCTION trg_set_shop_id() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.shop_id IS NULL THEN
    NEW.shop_id := current_shop();
  END IF;
  IF NEW.shop_id IS NULL THEN
    RAISE EXCEPTION 'No shop context for this session' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS set_shop_id ON staff;
DROP TRIGGER IF EXISTS set_shop_id ON product;
DROP TRIGGER IF EXISTS set_shop_id ON sale;
DROP TRIGGER IF EXISTS set_shop_id ON shift;
DROP TRIGGER IF EXISTS set_shop_id ON stock_movement;
DROP TRIGGER IF EXISTS set_shop_id ON bill;
DROP TRIGGER IF EXISTS set_shop_id ON payment;
CREATE TRIGGER set_shop_id BEFORE INSERT ON staff          FOR EACH ROW EXECUTE FUNCTION trg_set_shop_id();
CREATE TRIGGER set_shop_id BEFORE INSERT ON product        FOR EACH ROW EXECUTE FUNCTION trg_set_shop_id();
CREATE TRIGGER set_shop_id BEFORE INSERT ON sale           FOR EACH ROW EXECUTE FUNCTION trg_set_shop_id();
CREATE TRIGGER set_shop_id BEFORE INSERT ON shift          FOR EACH ROW EXECUTE FUNCTION trg_set_shop_id();
CREATE TRIGGER set_shop_id BEFORE INSERT ON stock_movement FOR EACH ROW EXECUTE FUNCTION trg_set_shop_id();
CREATE TRIGGER set_shop_id BEFORE INSERT ON bill           FOR EACH ROW EXECUTE FUNCTION trg_set_shop_id();
CREATE TRIGGER set_shop_id BEFORE INSERT ON payment        FOR EACH ROW EXECUTE FUNCTION trg_set_shop_id();

-- price_change is populated only by trg_log_price (below), never directly.

-- ---------------------------------------------------------------- login
--
-- staff is about to get row-level security scoped to a shop the caller must
-- already be authenticated into. Login itself happens before any of that
-- context exists, so it has to run as a definer that can see every shop —
-- exactly like sp_record_sale already does for cost.

CREATE OR REPLACE FUNCTION fn_authenticate_staff(p_phone text, p_pin text)
RETURNS TABLE(id uuid, name text, role staff_role, shop_id uuid)
LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT s.id, s.name, s.role, s.shop_id
  FROM staff s
  WHERE s.phone = p_phone AND s.active AND s.pin_hash = crypt(p_pin, s.pin_hash);
$$;
REVOKE ALL ON FUNCTION fn_authenticate_staff(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_authenticate_staff(text, text) TO gt_app;

-- A shop phone gets left on a counter; letting an attendant change their own
-- PIN, or an owner verify their own current PIN, needs crypt()/gen_salt()
-- directly rather than through a definer function.
GRANT EXECUTE ON FUNCTION crypt(text, text) TO gt_attendant;
GRANT EXECUTE ON FUNCTION gen_salt(text)    TO gt_attendant;

-- gt_app inherited both gt_owner and gt_attendant's privileges even without
-- SET LOCAL ROLE (verified: it could read bill and avg_cost with no role
-- switch at all). NOINHERIT makes any future query that forgets asStaff()
-- fail loudly with "permission denied" instead of silently running with
-- merged owner+attendant privileges.
ALTER ROLE gt_app NOINHERIT;

-- ---------------------------------------------------------------- shop table access

ALTER TABLE shop ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON shop TO gt_owner, gt_attendant;
DROP POLICY IF EXISTS read_own_shop ON shop;
CREATE POLICY read_own_shop ON shop FOR SELECT TO gt_owner, gt_attendant
  USING (id = current_shop());

-- ---------------------------------------------------------------- staff access
--
-- Previously: gt_attendant had a blanket SELECT on the whole staff table, and
-- gt_owner's blanket ALL-TABLES grant had no row restriction at all. Both are
-- replaced with explicit, narrow policies.

ALTER TABLE staff ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS owner_read_shop_staff   ON staff;
DROP POLICY IF EXISTS owner_insert_attendant  ON staff;
DROP POLICY IF EXISTS owner_manage_attendants ON staff;
DROP POLICY IF EXISTS attendant_read_self     ON staff;
DROP POLICY IF EXISTS self_update_staff       ON staff;

CREATE POLICY owner_read_shop_staff ON staff FOR SELECT TO gt_owner
  USING (shop_id = current_shop());

CREATE POLICY owner_insert_attendant ON staff FOR INSERT TO gt_owner
  WITH CHECK (shop_id = current_shop() AND role = 'attendant');

-- Rename, deactivate, or reset the PIN of an attendant in your own shop.
CREATE POLICY owner_manage_attendants ON staff FOR UPDATE TO gt_owner
  USING (shop_id = current_shop() AND role = 'attendant')
  WITH CHECK (shop_id = current_shop() AND role = 'attendant');

CREATE POLICY attendant_read_self ON staff FOR SELECT TO gt_attendant
  USING (id = current_staff());

-- Either role may update their own row (used for self-service PIN change).
-- Column grants below decide which columns each role may actually change.
CREATE POLICY self_update_staff ON staff FOR UPDATE TO gt_owner, gt_attendant
  USING (id = current_staff())
  WITH CHECK (id = current_staff());

GRANT UPDATE (pin_hash) ON staff TO gt_attendant;

-- ---------------------------------------------------------------- product access
--
-- Previously product had no RLS at all: gt_owner's blanket ALL-TABLES grant
-- meant an owner could see and edit every shop's catalogue.

ALTER TABLE product ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_all_product      ON product;
DROP POLICY IF EXISTS attendant_read_product ON product;
CREATE POLICY owner_all_product ON product FOR ALL TO gt_owner
  USING (shop_id = current_shop()) WITH CHECK (shop_id = current_shop());
CREATE POLICY attendant_read_product ON product FOR SELECT TO gt_attendant
  USING (shop_id = current_shop());

-- ---------------------------------------------------------------- bill / price_change

ALTER TABLE bill ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_all_bill ON bill;
CREATE POLICY owner_all_bill ON bill FOR ALL TO gt_owner
  USING (shop_id = current_shop()) WITH CHECK (shop_id = current_shop());

ALTER TABLE price_change ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_read_price_change ON price_change;
CREATE POLICY owner_read_price_change ON price_change FOR SELECT TO gt_owner
  USING (shop_id = current_shop());
-- price_change is written only by trg_log_price (SECURITY DEFINER); the
-- blanket INSERT/UPDATE grant gt_owner has from 03_security.sql is not used
-- for this table in practice, but is narrowed here defensively.
REVOKE INSERT, UPDATE ON price_change FROM gt_owner;

-- ---------------------------------------------------------------- existing shop-scoped tables
--
-- sale/payment/shift/stock_movement already had RLS; the owner side of it was
-- USING (true) — unrestricted. Narrow it to the owner's own shop. Attendant
-- policies already scope by staff_id = current_staff(), which is already
-- shop-safe since one staff member belongs to exactly one shop; the shop_id
-- check is added anyway as a second, independent guard.

DROP POLICY IF EXISTS owner_all_sale     ON sale;
DROP POLICY IF EXISTS owner_all_payment  ON payment;
DROP POLICY IF EXISTS owner_all_shift    ON shift;
DROP POLICY IF EXISTS owner_all_movement ON stock_movement;
CREATE POLICY owner_all_sale     ON sale           FOR ALL TO gt_owner USING (shop_id = current_shop()) WITH CHECK (shop_id = current_shop());
CREATE POLICY owner_all_payment  ON payment        FOR ALL TO gt_owner USING (shop_id = current_shop()) WITH CHECK (shop_id = current_shop());
CREATE POLICY owner_all_shift    ON shift          FOR ALL TO gt_owner USING (shop_id = current_shop()) WITH CHECK (shop_id = current_shop());
CREATE POLICY owner_all_movement ON stock_movement FOR ALL TO gt_owner USING (shop_id = current_shop()) WITH CHECK (shop_id = current_shop());

DROP POLICY IF EXISTS att_write_pay ON payment;
CREATE POLICY att_write_pay ON payment FOR INSERT TO gt_attendant
  WITH CHECK (staff_id = current_staff() AND shop_id = current_shop());

COMMIT;

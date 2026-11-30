-- 35_locations.sql
-- Branches ("locations") inside a shop, the columns that say where something happened and which
-- variant it was, and safety-net triggers that fill them while the app does not send them.
-- Additive. Safe to re-run.
BEGIN;

-- This file changes tables the app writes to on every sale. Locking them one by one, as each statement
-- gets to them, deadlocks with sales in progress. So take every lock first, before changing anything.
-- If one is busy, let go of them all, wait a moment and try again. Nine waits of at most 90 ms stay under
-- the 1 second after which PostgreSQL looks for a deadlock, so no request from the app is thrown out.
DO $$
BEGIN
  FOR attempt IN 1..60 LOOP
    BEGIN
      SET LOCAL lock_timeout = '90ms';
      LOCK TABLE shop, variant IN SHARE ROW EXCLUSIVE MODE;
      LOCK TABLE staff, sale, sale_line, shift, cash_out, stock_movement, writeoff_request IN ACCESS EXCLUSIVE MODE;
      RETURN;
    EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
      PERFORM pg_sleep(0.2);       -- the locks taken in this attempt are released here; let waiting requests through
    END;
  END LOOP;
  RAISE EXCEPTION 'The app was too busy to lock the tables. Nothing was changed: run it again at a quieter time.'
    USING ERRCODE = '55P03';
END $$;
SET LOCAL lock_timeout = '5s';

CREATE TABLE IF NOT EXISTS location (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id    uuid NOT NULL REFERENCES shop(id),
  name       text NOT NULL CHECK (name = btrim(name) AND length(name) > 0),
  kind       text NOT NULL DEFAULT 'store' CHECK (kind IN ('store', 'warehouse')),
  is_default boolean NOT NULL DEFAULT false,
  active     boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, id),
  CONSTRAINT location_default_is_active CHECK (NOT is_default OR active)
);
CREATE UNIQUE INDEX IF NOT EXISTS location_name_uniq   ON location (shop_id, lower(name));
CREATE UNIQUE INDEX IF NOT EXISTS location_one_default ON location (shop_id) WHERE is_default;
SELECT fn_apply_shop_rls('location');

-- Every shop always has an active default location.
CREATE OR REPLACE FUNCTION trg_shop_default_location() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  INSERT INTO location (shop_id, name, kind, is_default) VALUES (NEW.id, 'Main', 'store', true);
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION trg_shop_default_location() FROM PUBLIC;
DROP TRIGGER IF EXISTS shop_default_location ON shop;
CREATE TRIGGER shop_default_location AFTER INSERT ON shop FOR EACH ROW EXECUTE FUNCTION trg_shop_default_location();

-- Checked at commit, so switching the default (old one off, new one on) can be done in one transaction.
-- Deleting counts too, unless the whole shop is going. SECURITY DEFINER, so the check sees the same rows
-- whichever role is active when it runs.
CREATE OR REPLACE FUNCTION trg_location_default_present() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid;
BEGIN
  IF TG_OP = 'DELETE' THEN v_shop := OLD.shop_id; ELSE v_shop := NEW.shop_id; END IF;
  IF EXISTS (SELECT 1 FROM shop WHERE id = v_shop)
     AND NOT EXISTS (SELECT 1 FROM location WHERE shop_id = v_shop AND is_default AND active) THEN
    RAISE EXCEPTION 'A shop must keep one active default location' USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION trg_location_default_present() FROM PUBLIC;
DROP TRIGGER IF EXISTS location_default_present ON location;
CREATE CONSTRAINT TRIGGER location_default_present AFTER INSERT OR DELETE OR UPDATE OF is_default, active ON location
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION trg_location_default_present();

-- A branch carries stock and sales history, so it never moves to another shop.
CREATE OR REPLACE FUNCTION trg_location_no_move() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  RAISE EXCEPTION 'A branch cannot be moved to another shop' USING ERRCODE = '23514';
END $$;
REVOKE ALL ON FUNCTION trg_location_no_move() FROM PUBLIC;
DROP TRIGGER IF EXISTS location_stays_put ON location;
CREATE TRIGGER location_stays_put BEFORE UPDATE OF shop_id ON location
  FOR EACH ROW WHEN (OLD.shop_id IS DISTINCT FROM NEW.shop_id)
  EXECUTE FUNCTION trg_location_no_move();

-- Existing shops get their default location now.
INSERT INTO location (shop_id, name, kind, is_default)
SELECT s.id, 'Main', 'store', true FROM shop s
WHERE NOT EXISTS (SELECT 1 FROM location l WHERE l.shop_id = s.id AND l.is_default);

-- Audit starts after the backfill: creating the first locations is not a person's edit.
DROP TRIGGER IF EXISTS audit_location ON location;
CREATE TRIGGER audit_location AFTER INSERT OR UPDATE ON location FOR EACH ROW EXECUTE FUNCTION trg_audit();

-- ------------------------------------------------------------ where did it happen / which variant (all nullable for now)
ALTER TABLE staff            ADD COLUMN IF NOT EXISTS location_id uuid;     -- home branch, optional
ALTER TABLE sale             ADD COLUMN IF NOT EXISTS location_id uuid;
ALTER TABLE shift            ADD COLUMN IF NOT EXISTS location_id uuid;
ALTER TABLE cash_out         ADD COLUMN IF NOT EXISTS location_id uuid;
ALTER TABLE stock_movement   ADD COLUMN IF NOT EXISTS location_id uuid;
ALTER TABLE stock_movement   ADD COLUMN IF NOT EXISTS variant_id  uuid;
ALTER TABLE sale_line        ADD COLUMN IF NOT EXISTS variant_id  uuid;
ALTER TABLE writeoff_request ADD COLUMN IF NOT EXISTS variant_id  uuid;

-- NOT VALID: enforced on every new or changed row now; old rows are checked in the next step.
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('staff_location_fk',               'staff',            'FOREIGN KEY (shop_id, location_id) REFERENCES location (shop_id, id)'),
    ('sale_location_fk',                'sale',             'FOREIGN KEY (shop_id, location_id) REFERENCES location (shop_id, id)'),
    ('shift_location_fk',               'shift',            'FOREIGN KEY (shop_id, location_id) REFERENCES location (shop_id, id)'),
    ('cash_out_location_fk',            'cash_out',         'FOREIGN KEY (shop_id, location_id) REFERENCES location (shop_id, id)'),
    ('stock_movement_location_fk',      'stock_movement',   'FOREIGN KEY (shop_id, location_id) REFERENCES location (shop_id, id)'),
    ('stock_movement_variant_fk',       'stock_movement',   'FOREIGN KEY (shop_id, variant_id) REFERENCES variant (shop_id, id)'),
    ('stock_movement_variant_prod_fk',  'stock_movement',   'FOREIGN KEY (variant_id, product_id) REFERENCES variant (id, product_id)'),
    ('writeoff_request_variant_fk',     'writeoff_request', 'FOREIGN KEY (shop_id, variant_id) REFERENCES variant (shop_id, id)'),
    ('writeoff_request_variant_prod_fk','writeoff_request', 'FOREIGN KEY (variant_id, product_id) REFERENCES variant (id, product_id)'),
    ('sale_line_variant_prod_fk',       'sale_line',        'FOREIGN KEY (variant_id, product_id) REFERENCES variant (id, product_id)')
  ) AS x(name, tbl, def)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = r.name) THEN
      EXECUTE format('ALTER TABLE %I ADD CONSTRAINT %I %s NOT VALID', r.tbl, r.name, r.def);
    END IF;
  END LOOP;
END $$;

-- Stock on hand is summed per variant and location; this index answers that without touching the table rows.
CREATE INDEX IF NOT EXISTS stock_movement_variant_loc_idx ON stock_movement (variant_id, location_id) INCLUDE (qty_delta);
CREATE INDEX IF NOT EXISTS stock_movement_loc_time_idx    ON stock_movement (shop_id, location_id, occurred_at);
CREATE INDEX IF NOT EXISTS sale_loc_time_idx              ON sale (shop_id, location_id, occurred_at);
CREATE INDEX IF NOT EXISTS shift_location_idx             ON shift (shop_id, location_id);
CREATE INDEX IF NOT EXISTS cash_out_loc_time_idx          ON cash_out (shop_id, location_id, occurred_at);
CREATE INDEX IF NOT EXISTS sale_line_variant_idx          ON sale_line (variant_id);
CREATE INDEX IF NOT EXISTS writeoff_request_variant_idx   ON writeoff_request (variant_id);

-- ------------------------------------------------------------ safety nets: fill the new columns when code does not
-- Where: stock that moves because of a sale (selling it, or voiding it) moves at the SALE's branch, so the
-- two cancel out branch by branch, even if that branch has closed since. A sale from before this file has no
-- branch and counts as the default one. Everything else: the person's home branch if it is open, else the default.
CREATE OR REPLACE FUNCTION trg_fill_location() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid; v_loc uuid; v_for_sale boolean := false;
BEGIN
  IF NEW.location_id IS NOT NULL THEN RETURN NEW; END IF;
  v_shop := COALESCE(NEW.shop_id, (SELECT shop_id FROM staff WHERE id = NEW.staff_id));
  -- nested on purpose: shift and sale have no sale_id column, so it may only be read for stock_movement
  IF TG_TABLE_NAME = 'stock_movement' THEN
    IF NEW.sale_id IS NOT NULL THEN
      v_for_sale := true;
      SELECT location_id INTO v_loc FROM sale WHERE id = NEW.sale_id AND shop_id = v_shop;
    END IF;
  END IF;
  IF NOT v_for_sale THEN
    SELECT l.id INTO v_loc FROM staff s JOIN location l ON l.id = s.location_id AND l.shop_id = s.shop_id AND l.active
     WHERE s.id = NEW.staff_id AND s.shop_id = v_shop;
  END IF;
  IF v_loc IS NULL THEN
    SELECT id INTO v_loc FROM location WHERE shop_id = v_shop AND is_default AND active;
  END IF;
  NEW.location_id := v_loc;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION trg_fill_location() FROM PUBLIC;

-- Which variant: a void puts back what the sale took out. Otherwise the product's only variant;
-- a product with several (switched off ones included) must say which, so nothing is ever guessed.
CREATE OR REPLACE FUNCTION trg_fill_variant() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_n integer; v_id uuid;
BEGIN
  IF NEW.variant_id IS NOT NULL THEN RETURN NEW; END IF;
  IF TG_TABLE_NAME = 'stock_movement' THEN
    IF NEW.sale_id IS NOT NULL AND NEW.reason = 'sale_void' THEN
      SELECT count(DISTINCT variant_id), (array_agg(variant_id))[1] INTO v_n, v_id
        FROM sale_line WHERE sale_id = NEW.sale_id AND product_id = NEW.product_id AND variant_id IS NOT NULL;
      IF v_n = 1 THEN
        NEW.variant_id := v_id;
        RETURN NEW;
      END IF;
    END IF;
  END IF;
  SELECT count(*), (array_agg(id))[1] INTO v_n, v_id FROM variant WHERE product_id = NEW.product_id;
  IF v_n = 1 THEN
    NEW.variant_id := v_id;
  ELSIF v_n > 1 THEN
    RAISE EXCEPTION 'This product comes in several variants: say which size and colour' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION trg_fill_variant() FROM PUBLIC;

DROP TRIGGER IF EXISTS fill_location ON sale;
DROP TRIGGER IF EXISTS fill_location ON shift;
DROP TRIGGER IF EXISTS fill_location ON cash_out;
DROP TRIGGER IF EXISTS fill_location ON stock_movement;
CREATE TRIGGER fill_location BEFORE INSERT ON sale           FOR EACH ROW EXECUTE FUNCTION trg_fill_location();
CREATE TRIGGER fill_location BEFORE INSERT ON shift          FOR EACH ROW EXECUTE FUNCTION trg_fill_location();
CREATE TRIGGER fill_location BEFORE INSERT ON cash_out       FOR EACH ROW EXECUTE FUNCTION trg_fill_location();
CREATE TRIGGER fill_location BEFORE INSERT ON stock_movement FOR EACH ROW EXECUTE FUNCTION trg_fill_location();
DROP TRIGGER IF EXISTS fill_variant ON sale_line;
DROP TRIGGER IF EXISTS fill_variant ON stock_movement;
DROP TRIGGER IF EXISTS fill_variant ON writeoff_request;
CREATE TRIGGER fill_variant BEFORE INSERT ON sale_line        FOR EACH ROW EXECUTE FUNCTION trg_fill_variant();
CREATE TRIGGER fill_variant BEFORE INSERT ON stock_movement   FOR EACH ROW EXECUTE FUNCTION trg_fill_variant();
CREATE TRIGGER fill_variant BEFORE INSERT ON writeoff_request FOR EACH ROW EXECUTE FUNCTION trg_fill_variant();

COMMIT;

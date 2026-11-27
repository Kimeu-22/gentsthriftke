-- 32_variants.sql
-- Variants (what is sold and stocked), their option values, label helpers, code lookup, price log. Additive. Safe to re-run.
BEGIN;

CREATE TABLE IF NOT EXISTS variant (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id       uuid NOT NULL REFERENCES shop(id),
  product_id    uuid NOT NULL,
  sku           text CHECK (sku IS NULL OR (sku = btrim(sku) AND length(sku) BETWEEN 1 AND 64)),
  barcode       text CHECK (barcode IS NULL OR barcode ~ '^[A-Za-z0-9._-]{4,48}$'),
  sell_price    numeric(10,2) NOT NULL CHECK (sell_price >= 0),
  reorder_level integer NOT NULL DEFAULT 2 CHECK (reorder_level >= 0),
  track_stock   boolean NOT NULL DEFAULT true,       -- false for services such as a delivery fee
  active        boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, id),
  UNIQUE (id, product_id),
  CONSTRAINT variant_product_fk FOREIGN KEY (shop_id, product_id) REFERENCES product (shop_id, id)
);
CREATE UNIQUE INDEX IF NOT EXISTS variant_sku_uniq     ON variant (shop_id, lower(sku)) WHERE sku IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS variant_barcode_uniq ON variant (shop_id, barcode)    WHERE barcode IS NOT NULL;
CREATE INDEX        IF NOT EXISTS variant_product_idx  ON variant (product_id);

CREATE TABLE IF NOT EXISTS variant_option_value (
  shop_id         uuid NOT NULL REFERENCES shop(id),
  variant_id      uuid NOT NULL,
  product_id      uuid NOT NULL,
  option_type_id  uuid NOT NULL,
  option_value_id uuid NOT NULL,
  PRIMARY KEY (variant_id, option_type_id),                                     -- one value per option
  CONSTRAINT vov_variant_fk  FOREIGN KEY (shop_id, variant_id)                  REFERENCES variant (shop_id, id),
  CONSTRAINT vov_product_fk  FOREIGN KEY (variant_id, product_id)               REFERENCES variant (id, product_id),
  CONSTRAINT vov_declared_fk FOREIGN KEY (product_id, option_type_id)           REFERENCES product_option (product_id, option_type_id),
  CONSTRAINT vov_value_fk    FOREIGN KEY (option_value_id, option_type_id)      REFERENCES option_value (id, option_type_id)
);
CREATE INDEX IF NOT EXISTS vov_value_idx ON variant_option_value (option_value_id);

SELECT fn_apply_shop_rls('variant');
SELECT fn_apply_shop_rls('variant_option_value');

-- ------------------------------------------------------------ completeness and uniqueness, checked at commit
CREATE OR REPLACE FUNCTION fn_check_variant(p_variant uuid) RETURNS void
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE v_product uuid; v_active boolean; v_declared integer; v_have integer; v_key text;
BEGIN
  SELECT product_id INTO v_product FROM variant WHERE id = p_variant;
  IF NOT FOUND THEN RETURN; END IF;
  -- Saves that touch the same product take turns from here until they commit. Without this, two
  -- overlapping saves each check before they can see the other, and both create the same variant.
  -- The statements below then see what the earlier save committed (read committed isolation, which
  -- is what the app uses). A row lock, not an advisory lock, so a bulk backfill cannot run out of
  -- lock slots. NO KEY UPDATE does not clash with the key lock that inserting a variant takes.
  PERFORM 1 FROM product WHERE id = v_product FOR NO KEY UPDATE;
  SELECT active INTO v_active FROM variant WHERE id = p_variant;
  SELECT count(*) INTO v_declared FROM product_option WHERE product_id = v_product;
  SELECT count(*), string_agg(option_value_id::text, ',' ORDER BY option_type_id)
    INTO v_have, v_key FROM variant_option_value WHERE variant_id = p_variant;
  IF v_have <> v_declared THEN
    RAISE EXCEPTION 'A variant needs exactly one value for each option its product uses (has %, needs %)', v_have, v_declared
      USING ERRCODE = '23514';
  END IF;
  IF v_active AND EXISTS (
       SELECT 1 FROM variant o
       WHERE o.product_id = v_product AND o.id <> p_variant AND o.active
         AND (SELECT string_agg(x.option_value_id::text, ',' ORDER BY x.option_type_id)
                FROM variant_option_value x WHERE x.variant_id = o.id) IS NOT DISTINCT FROM v_key) THEN
    RAISE EXCEPTION 'This product already has an active variant with the same options' USING ERRCODE = '23505';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION trg_variant_check_variant() RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN PERFORM fn_check_variant(NEW.id); RETURN NULL; END $$;
-- Both sides are checked: moving a row changes the one it left as well as the one it joined.
CREATE OR REPLACE FUNCTION trg_variant_check_value() RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN PERFORM fn_check_variant(OLD.variant_id); END IF;
  IF TG_OP <> 'DELETE' THEN PERFORM fn_check_variant(NEW.variant_id); END IF;
  RETURN NULL;
END $$;
CREATE OR REPLACE FUNCTION trg_variant_check_declared() RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE r record;
BEGIN
  -- the side that does not exist for this operation is NULL and matches nothing
  FOR r IN SELECT id FROM variant WHERE product_id IN (OLD.product_id, NEW.product_id) ORDER BY product_id, id LOOP
    PERFORM fn_check_variant(r.id);
  END LOOP;
  RETURN NULL;
END $$;

-- A variant will carry its own stock and sales history, so it never moves to another product or shop.
CREATE OR REPLACE FUNCTION trg_variant_no_move() RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  RAISE EXCEPTION 'A variant cannot be moved to another product or shop' USING ERRCODE = '23514';
END $$;
DROP TRIGGER IF EXISTS variant_stays_put ON variant;
CREATE TRIGGER variant_stays_put BEFORE UPDATE OF product_id, shop_id ON variant
  FOR EACH ROW WHEN (OLD.product_id IS DISTINCT FROM NEW.product_id OR OLD.shop_id IS DISTINCT FROM NEW.shop_id)
  EXECUTE FUNCTION trg_variant_no_move();

DROP TRIGGER IF EXISTS variant_complete ON variant;
CREATE CONSTRAINT TRIGGER variant_complete AFTER INSERT OR UPDATE OF active ON variant
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION trg_variant_check_variant();
DROP TRIGGER IF EXISTS variant_value_complete ON variant_option_value;
CREATE CONSTRAINT TRIGGER variant_value_complete AFTER INSERT OR UPDATE OR DELETE ON variant_option_value
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION trg_variant_check_value();
DROP TRIGGER IF EXISTS product_option_complete ON product_option;
CREATE CONSTRAINT TRIGGER product_option_complete AFTER INSERT OR UPDATE OR DELETE ON product_option
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION trg_variant_check_declared();

-- ------------------------------------------------------------ labels, used for display and for sale-line snapshots
-- 'M / Navy', in the order the product lists its options. Empty text for a variant with no options.
CREATE OR REPLACE FUNCTION fn_variant_label(p_variant uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
  SELECT COALESCE(string_agg(ov.label, ' / ' ORDER BY po.position, ot.name), '')
  FROM variant_option_value x
  JOIN product_option po ON po.product_id = x.product_id AND po.option_type_id = x.option_type_id
  JOIN option_type    ot ON ot.id = x.option_type_id
  JOIN option_value   ov ON ov.id = x.option_value_id
  WHERE x.variant_id = p_variant;
$$;

-- The size or the colour label of a variant, or NULL.
CREATE OR REPLACE FUNCTION fn_variant_kind_label(p_variant uuid, p_kind text) RETURNS text
LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
  SELECT ov.label
  FROM variant_option_value x
  JOIN option_type  ot ON ot.id = x.option_type_id AND ot.kind = p_kind
  JOIN option_value ov ON ov.id = x.option_value_id
  WHERE x.variant_id = p_variant
  LIMIT 1;
$$;

-- ------------------------------------------------------------ scan or type a code: barcode first, then SKU
-- The barcode feature is on hold. The column, its one-per-shop rule and this lookup are here so that
-- adding the feature later needs no database change. Nothing in the app uses them yet.
CREATE OR REPLACE FUNCTION fn_find_variant_by_code(p_code text)
RETURNS TABLE (variant_id uuid, product_id uuid, matched_on text)
LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
  SELECT v.id, v.product_id, 'barcode'::text FROM variant v
   WHERE v.barcode = btrim(p_code) AND v.active
  UNION ALL
  SELECT v.id, v.product_id, 'sku'::text FROM variant v
   WHERE lower(v.sku) = lower(btrim(p_code)) AND v.active
     AND NOT EXISTS (SELECT 1 FROM variant b WHERE b.barcode = btrim(p_code) AND b.active)
  LIMIT 1;
$$;
REVOKE ALL ON FUNCTION fn_find_variant_by_code(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_find_variant_by_code(text) TO gt_owner, gt_attendant;
REVOKE ALL ON FUNCTION fn_variant_label(uuid), fn_variant_kind_label(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_variant_label(uuid), fn_variant_kind_label(uuid, text) TO gt_owner, gt_attendant;

-- ------------------------------------------------------------ who changed a price, and audit
ALTER TABLE price_change ADD COLUMN IF NOT EXISTS variant_id uuid;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'price_change_variant_fk') THEN
    ALTER TABLE price_change ADD CONSTRAINT price_change_variant_fk
      FOREIGN KEY (shop_id, variant_id) REFERENCES variant (shop_id, id);
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS price_change_variant_idx ON price_change (variant_id, changed_at DESC) WHERE variant_id IS NOT NULL;

CREATE OR REPLACE FUNCTION trg_log_variant_price() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_actor uuid := NULLIF(current_setting('app.staff_id', true), '')::uuid;
BEGIN
  -- A change made by the temporary product-to-variant sync (Step 6) is already logged by the product trigger.
  IF pg_trigger_depth() > 1 THEN RETURN NULL; END IF;
  IF NEW.sell_price IS DISTINCT FROM OLD.sell_price THEN
    IF v_actor IS NULL THEN
      RAISE EXCEPTION 'A price change must say who made it' USING ERRCODE = '23502';
    END IF;
    INSERT INTO price_change (product_id, variant_id, shop_id, old_price, new_price, changed_by)
    VALUES (NEW.product_id, NEW.id, NEW.shop_id, OLD.sell_price, NEW.sell_price, v_actor);
  END IF;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION trg_log_variant_price() FROM PUBLIC;
DROP TRIGGER IF EXISTS variant_price_logged ON variant;
CREATE TRIGGER variant_price_logged AFTER UPDATE OF sell_price ON variant
  FOR EACH ROW EXECUTE FUNCTION trg_log_variant_price();
DROP TRIGGER IF EXISTS audit_variant ON variant;
CREATE TRIGGER audit_variant AFTER INSERT OR UPDATE ON variant
  FOR EACH ROW EXECUTE FUNCTION trg_audit();

COMMIT;

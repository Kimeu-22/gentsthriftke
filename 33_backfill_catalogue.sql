-- 33_backfill_catalogue.sql
-- Default variants, categories from the old text, and the product-to-variant compatibility layer.
-- Idempotent: running it again adds nothing. Run Steps 3 to 5 first.
BEGIN;

-- A backfill is not a person's edit, so keep it out of the audit log.
ALTER TABLE product DISABLE TRIGGER audit_product;
ALTER TABLE variant DISABLE TRIGGER audit_variant;

-- ------------------------------------------------------------ categories from the old free text
-- A category keeps the shop's own spelling. Only a name typed entirely in lower case gets a capital
-- first letter. (initcap() is not used: it turns "Men's" into "Men'S".)
CREATE OR REPLACE FUNCTION fn_category_name(p_text text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE WHEN t = lower(t) THEN upper(left(t, 1)) || substr(t, 2) ELSE t END
    FROM (SELECT btrim(p_text) AS t) x;
$$;

-- Spellings that differ only in capitals or outer spaces are one category. The spelling used by
-- most products wins, then the oldest.
INSERT INTO category (shop_id, name)
SELECT s.shop_id, fn_category_name(s.spelling)
FROM (
  SELECT shop_id, spelling,
         row_number() OVER (PARTITION BY shop_id, lower(spelling)
                            ORDER BY count(*) DESC, min(created_at), spelling COLLATE "C") AS choice
  FROM (SELECT shop_id, btrim(category) AS spelling, created_at FROM product
         WHERE category_id IS NULL AND btrim(category) <> '') typed
  GROUP BY shop_id, spelling
) s
WHERE s.choice = 1
  AND NOT EXISTS (SELECT 1 FROM category c
                  WHERE c.shop_id = s.shop_id AND c.parent_id IS NULL AND lower(c.name) = lower(s.spelling));

UPDATE product p SET category_id = c.id
FROM category c
WHERE p.category_id IS NULL AND c.shop_id = p.shop_id AND c.parent_id IS NULL
  AND lower(c.name) = lower(btrim(p.category));

-- ------------------------------------------------------------ one default variant per product that has none
-- A SKU that is blank, too long, or a repeat within the shop is left empty rather than failing the step.
INSERT INTO variant (shop_id, product_id, sku, sell_price, reorder_level, active)
SELECT p.shop_id, p.id,
       CASE WHEN length(btrim(p.sku)) BETWEEN 1 AND 64
             AND row_number() OVER (PARTITION BY p.shop_id, lower(btrim(p.sku)) ORDER BY p.created_at, p.id) = 1
            THEN btrim(p.sku) END,
       p.sell_price, p.reorder_level, p.active
FROM product p
WHERE NOT EXISTS (SELECT 1 FROM variant v WHERE v.product_id = p.id);

-- Run the commit-time variant checks now. PostgreSQL will not alter a table while checks are still queued,
-- and this proves every backfilled variant is complete before anything else happens.
SET CONSTRAINTS ALL IMMEDIATE;

ALTER TABLE product ENABLE TRIGGER audit_product;
ALTER TABLE variant ENABLE TRIGGER audit_variant;

-- ------------------------------------------------------------ temporary: old code paths keep working
CREATE OR REPLACE FUNCTION trg_product_default_variant() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM variant WHERE product_id = NEW.id) THEN
    INSERT INTO variant (shop_id, product_id, sku, sell_price, reorder_level, active)
    VALUES (NEW.shop_id, NEW.id,
            CASE WHEN length(btrim(NEW.sku)) BETWEEN 1 AND 64 THEN btrim(NEW.sku) END,
            NEW.sell_price, NEW.reorder_level, NEW.active);
  END IF;
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS product_default_variant ON product;
CREATE TRIGGER product_default_variant AFTER INSERT ON product
  FOR EACH ROW EXECUTE FUNCTION trg_product_default_variant();

-- Only what changed on the product is copied, so a price change does not undo anything else set on the variant.
CREATE OR REPLACE FUNCTION trg_product_sync_variant() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  UPDATE variant v
     SET sell_price    = CASE WHEN NEW.sell_price    IS DISTINCT FROM OLD.sell_price    THEN NEW.sell_price    ELSE v.sell_price    END,
         reorder_level = CASE WHEN NEW.reorder_level IS DISTINCT FROM OLD.reorder_level THEN NEW.reorder_level ELSE v.reorder_level END,
         active        = CASE WHEN NEW.active        IS DISTINCT FROM OLD.active        THEN NEW.active        ELSE v.active        END,
         sku           = CASE WHEN NEW.sku           IS NOT DISTINCT FROM OLD.sku       THEN v.sku
                              WHEN length(btrim(NEW.sku)) BETWEEN 1 AND 64              THEN btrim(NEW.sku) END
   WHERE v.product_id = NEW.id
     AND (SELECT count(*) FROM variant x WHERE x.product_id = NEW.id) = 1;
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS product_sync_variant ON product;
CREATE TRIGGER product_sync_variant AFTER UPDATE OF sell_price, sku, reorder_level, active ON product
  FOR EACH ROW
  WHEN (OLD.sell_price IS DISTINCT FROM NEW.sell_price OR OLD.sku IS DISTINCT FROM NEW.sku
        OR OLD.reorder_level IS DISTINCT FROM NEW.reorder_level OR OLD.active IS DISTINCT FROM NEW.active)
  EXECUTE FUNCTION trg_product_sync_variant();

-- Temporary: the current app and the importer write the category as text. Keep category_id in step,
-- or products added from now on would have no category once the old text is retired.
-- REMOVE THIS in the step that switches the app (planned 49_), before product.category is dropped:
-- this trigger reads that column.
CREATE OR REPLACE FUNCTION trg_product_link_category() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
  v_shop uuid := COALESCE(NEW.shop_id, current_shop());   -- may run before the shop is filled in
  v_text text := btrim(COALESCE(NEW.category, ''));
  v_id   uuid;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.category_id IS NOT NULL THEN RETURN NEW; END IF;               -- the caller chose one
  ELSE
    IF NEW.category_id IS DISTINCT FROM OLD.category_id THEN RETURN NEW; END IF;
    IF lower(v_text) = lower(btrim(COALESCE(OLD.category, ''))) THEN RETURN NEW; END IF;   -- same category
  END IF;
  IF v_text = '' OR v_shop IS NULL THEN
    NEW.category_id := NULL;
    RETURN NEW;
  END IF;
  SELECT id INTO v_id FROM category WHERE shop_id = v_shop AND parent_id IS NULL AND lower(name) = lower(v_text);
  IF v_id IS NULL THEN
    -- Two saves may both find it missing. ON CONFLICT waits for the other one, then does nothing,
    -- and the lookup below finds the row it saved. Without it the second save would fail.
    INSERT INTO category (shop_id, name) VALUES (v_shop, fn_category_name(v_text)) ON CONFLICT DO NOTHING;
    SELECT id INTO v_id FROM category WHERE shop_id = v_shop AND parent_id IS NULL AND lower(name) = lower(v_text);
  END IF;
  NEW.category_id := v_id;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS product_link_category ON product;
CREATE TRIGGER product_link_category BEFORE INSERT OR UPDATE OF category ON product
  FOR EACH ROW EXECUTE FUNCTION trg_product_link_category();

-- ------------------------------------------------------------ permanent: a product always has a variant
CREATE OR REPLACE FUNCTION trg_product_needs_variant() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM variant WHERE product_id = NEW.id) THEN
    RAISE EXCEPTION 'Every product needs at least one variant' USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS product_needs_variant ON product;
CREATE CONSTRAINT TRIGGER product_needs_variant AFTER INSERT ON product
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION trg_product_needs_variant();

COMMIT;

-- 38_sale_line_snapshot.sql
-- A sale line keeps what the item was called when it was sold: name, variant, SKU, barcode, brand,
-- category, size and colour. A trigger fills them on every new line; existing lines are filled once
-- with TODAY's names, because the names on the day were not stored. Safe to re-run.
-- Check first with preflight/38_sale_line_snapshot.sql.
BEGIN;

-- Adding columns needs an exclusive lock on sale_line, so take it first, in short attempts (see 35_).
-- Until this file commits, the app can neither save a sale nor read screens that use sale lines.
DO $$
BEGIN
  FOR attempt IN 1..60 LOOP
    BEGIN
      SET LOCAL lock_timeout = '90ms';
      LOCK TABLE sale_line IN ACCESS EXCLUSIVE MODE;
      RETURN;
    EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
      PERFORM pg_sleep(0.2);
    END;
  END LOOP;
  RAISE EXCEPTION 'The app was too busy to lock the tables. Nothing was changed: run it again at a quieter time.'
    USING ERRCODE = '55P03';
END $$;
SET LOCAL lock_timeout = '5s';

ALTER TABLE sale_line
  ADD COLUMN IF NOT EXISTS product_name  text,
  ADD COLUMN IF NOT EXISTS variant_label text,
  ADD COLUMN IF NOT EXISTS sku           text,
  ADD COLUMN IF NOT EXISTS barcode       text,
  ADD COLUMN IF NOT EXISTS brand_name    text,
  ADD COLUMN IF NOT EXISTS category_name text,
  ADD COLUMN IF NOT EXISTS size_label    text,
  ADD COLUMN IF NOT EXISTS colour_label  text;

-- Fills only what the caller left empty. Runs after fill_variant (triggers fire in name order).
-- The category is the linked category's name. Without one, the product's typed text with the same rule
-- 33_ used: the shop's own spelling, a capital only on a name typed all in lower case. The rule is
-- written out here, not called from fn_category_name, so dropping that function cannot break selling.
-- BEFORE product.category is dropped, replace this function: it reads that column.
CREATE OR REPLACE FUNCTION trg_sale_line_snapshot() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NEW.variant_id IS NULL THEN RETURN NEW; END IF;
  SELECT COALESCE(NEW.product_name,  p.name),
         COALESCE(NEW.variant_label, fn_variant_label(v.id)),
         COALESCE(NEW.sku,           v.sku),
         COALESCE(NEW.barcode,       v.barcode),
         COALESCE(NEW.brand_name,    b.name),
         COALESCE(NEW.category_name, c.name,
                  (SELECT CASE WHEN t = lower(t) THEN upper(left(t, 1)) || substr(t, 2) ELSE t END
                     FROM (SELECT NULLIF(btrim(p.category), '') AS t) typed)),
         COALESCE(NEW.size_label,    fn_variant_kind_label(v.id, 'size')),
         COALESCE(NEW.colour_label,  fn_variant_kind_label(v.id, 'colour'))
    INTO NEW.product_name, NEW.variant_label, NEW.sku, NEW.barcode,
         NEW.brand_name, NEW.category_name, NEW.size_label, NEW.colour_label
    FROM variant v
    JOIN product p ON p.id = v.product_id
    LEFT JOIN brand b    ON b.id = p.brand_id
    LEFT JOIN category c ON c.id = p.category_id
   WHERE v.id = NEW.variant_id;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION trg_sale_line_snapshot() FROM PUBLIC;
DROP TRIGGER IF EXISTS snapshot ON sale_line;
CREATE TRIGGER snapshot BEFORE INSERT ON sale_line FOR EACH ROW EXECUTE FUNCTION trg_sale_line_snapshot();

-- Existing lines. The labels are worked out once per variant (MATERIALIZED), not once per sale line.
-- A line that already has a name is never touched again.
WITH today AS MATERIALIZED (
  SELECT v.id AS variant_id, p.name AS product_name, fn_variant_label(v.id) AS variant_label, v.sku, v.barcode,
         b.name AS brand_name,
         COALESCE(c.name,
                  (SELECT CASE WHEN t = lower(t) THEN upper(left(t, 1)) || substr(t, 2) ELSE t END
                     FROM (SELECT NULLIF(btrim(p.category), '') AS t) typed)) AS category_name,
         fn_variant_kind_label(v.id, 'size')   AS size_label,
         fn_variant_kind_label(v.id, 'colour') AS colour_label
    FROM variant v
    JOIN product p ON p.id = v.product_id
    LEFT JOIN brand b    ON b.id = p.brand_id
    LEFT JOIN category c ON c.id = p.category_id
   WHERE v.id IN (SELECT variant_id FROM sale_line WHERE product_name IS NULL)
)
UPDATE sale_line l SET
  product_name  = t.product_name,
  variant_label = COALESCE(l.variant_label, t.variant_label),
  sku           = COALESCE(l.sku,           t.sku),
  barcode       = COALESCE(l.barcode,       t.barcode),
  brand_name    = COALESCE(l.brand_name,    t.brand_name),
  category_name = COALESCE(l.category_name, t.category_name),
  size_label    = COALESCE(l.size_label,    t.size_label),
  colour_label  = COALESCE(l.colour_label,  t.colour_label)
FROM today t
WHERE l.variant_id = t.variant_id AND l.product_name IS NULL;

-- prove it before saving
DO $$
DECLARE v_left bigint;
BEGIN
  SELECT count(*) INTO v_left FROM sale_line WHERE product_name IS NULL OR variant_label IS NULL;
  IF v_left > 0 THEN
    RAISE EXCEPTION '% sale line(s) could not be given a name. Nothing was changed.', v_left USING ERRCODE = '23514';
  END IF;
END $$;

COMMIT;

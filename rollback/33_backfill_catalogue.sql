-- Undoes 33_backfill_catalogue.sql. It lives in rollback/ so migrate.mjs never picks it up.
--
-- WARNING: this deletes EVERY variant and EVERY category, including any made by hand after
-- Step 6, and unlinks all products from categories. Products, their text category, prices,
-- stock, sales, brands, collections and option lists are not touched.
-- ONLY use this before the later steps are applied. Once sales or stock point at variants
-- it must not be used.
--
-- It also removes the history row. Without that, migrate.mjs would think file 33 is still
-- applied and would never apply it again.
BEGIN;
DROP TRIGGER IF EXISTS product_needs_variant ON product;
DROP TRIGGER IF EXISTS product_link_category ON product;
DROP TRIGGER IF EXISTS product_sync_variant ON product;
DROP TRIGGER IF EXISTS product_default_variant ON product;
DROP FUNCTION IF EXISTS trg_product_needs_variant();
DROP FUNCTION IF EXISTS trg_product_link_category();
DROP FUNCTION IF EXISTS trg_product_sync_variant();
DROP FUNCTION IF EXISTS trg_product_default_variant();
DROP FUNCTION IF EXISTS fn_category_name(text);
ALTER TABLE product DISABLE TRIGGER audit_product;
ALTER TABLE variant DISABLE TRIGGER audit_variant;
UPDATE price_change SET variant_id = NULL WHERE variant_id IS NOT NULL;
DELETE FROM variant_option_value;
DELETE FROM variant;
UPDATE product SET category_id = NULL WHERE category_id IS NOT NULL;
DELETE FROM category;
ALTER TABLE product ENABLE TRIGGER audit_product;
ALTER TABLE variant ENABLE TRIGGER audit_variant;
DELETE FROM public.schema_migrations WHERE filename = '33_backfill_catalogue.sql';
COMMIT;

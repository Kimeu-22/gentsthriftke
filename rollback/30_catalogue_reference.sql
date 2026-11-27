-- Undoes 30_catalogue_reference.sql. It lives in rollback/ so migrate.mjs never picks it up.
--
-- WARNING: this deletes every brand, category and collection that has been created, and the
-- links from products to them. Product names, prices, stock, sales and the old text column
-- product.category are not touched.
-- Later steps build on these tables, so undo those first.
--
-- It also removes the history row. Without that, migrate.mjs would think file 30 is still
-- applied and would never apply it again.
BEGIN;
ALTER TABLE product DROP CONSTRAINT IF EXISTS product_brand_fk,
                    DROP CONSTRAINT IF EXISTS product_category_fk,
                    DROP CONSTRAINT IF EXISTS product_collection_fk;
DROP INDEX IF EXISTS product_brand_idx, product_category_idx, product_collection_idx;
ALTER TABLE product DROP COLUMN IF EXISTS brand_id, DROP COLUMN IF EXISTS category_id, DROP COLUMN IF EXISTS collection_id;
DROP TABLE IF EXISTS collection;
DROP TABLE IF EXISTS category;
DROP FUNCTION IF EXISTS trg_category_no_cycle();
DROP TABLE IF EXISTS brand;
ALTER TABLE product DROP CONSTRAINT IF EXISTS product_shop_id_id_key;
DROP FUNCTION IF EXISTS fn_apply_shop_rls(text, boolean, boolean, boolean);
DELETE FROM public.schema_migrations WHERE filename = '30_catalogue_reference.sql';
COMMIT;

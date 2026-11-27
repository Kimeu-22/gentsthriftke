-- Undoes 32_variants.sql. It lives in rollback/ so migrate.mjs never picks it up.
--
-- WARNING: this deletes every variant and its size and colour choices. Products, their prices,
-- stock, sales, options, brands, categories and collections are not touched. Rows in
-- price_change stay, but lose the note of which variant they were for.
-- ONLY use this before Step 6 (33_) and later are applied. Undo those first.
--
-- It also removes the history row. Without that, migrate.mjs would think file 32 is still
-- applied and would never apply it again.
BEGIN;
DROP TRIGGER IF EXISTS audit_variant ON variant;
DROP TRIGGER IF EXISTS variant_price_logged ON variant;
DROP FUNCTION IF EXISTS trg_log_variant_price();
DROP INDEX IF EXISTS price_change_variant_idx;
ALTER TABLE price_change DROP CONSTRAINT IF EXISTS price_change_variant_fk;
ALTER TABLE price_change DROP COLUMN IF EXISTS variant_id;
DROP TRIGGER IF EXISTS product_option_complete ON product_option;
DROP TRIGGER IF EXISTS variant_value_complete ON variant_option_value;
DROP TRIGGER IF EXISTS variant_complete ON variant;
DROP TRIGGER IF EXISTS variant_stays_put ON variant;
DROP FUNCTION IF EXISTS fn_find_variant_by_code(text);
DROP FUNCTION IF EXISTS fn_variant_kind_label(uuid, text);
DROP FUNCTION IF EXISTS fn_variant_label(uuid);
DROP FUNCTION IF EXISTS trg_variant_check_declared();
DROP FUNCTION IF EXISTS trg_variant_check_value();
DROP FUNCTION IF EXISTS trg_variant_check_variant();
DROP FUNCTION IF EXISTS trg_variant_no_move();
DROP FUNCTION IF EXISTS fn_check_variant(uuid);
DROP TABLE IF EXISTS variant_option_value;
DROP TABLE IF EXISTS variant;
DELETE FROM public.schema_migrations WHERE filename = '32_variants.sql';
COMMIT;

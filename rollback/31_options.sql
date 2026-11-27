-- Undoes 31_options.sql. It lives in rollback/ so migrate.mjs never picks it up.
--
-- WARNING: this deletes every option type (Size, Colour ...), every value (S, M, Navy ...)
-- and every record of which options a product uses. Products, prices, stock, sales, brands,
-- categories and collections are not touched.
-- Later steps (variants) build on these tables, so undo those first.
--
-- It also removes the history row. Without that, migrate.mjs would think file 31 is still
-- applied and would never apply it again.
BEGIN;
DROP FUNCTION IF EXISTS fn_seed_standard_options(uuid);
DROP TABLE IF EXISTS product_option;
DROP TABLE IF EXISTS option_value;
DROP TABLE IF EXISTS option_type;
DELETE FROM public.schema_migrations WHERE filename = '31_options.sql';
COMMIT;

-- Undoes 36_backfill_variant_location.sql. It lives in rollback/ so migrate.mjs never picks it up.
--
-- It deliberately KEEPS the filled-in branches and variants. Since 35_ the app has been saving them on
-- new rows, and nothing marks which rows 36_ filled, so blanking the columns would destroy real records.
-- The values are correct and harmless without 36_, and the checked foreign keys can stay checked.
--
-- All it does is remove the history row, so migrate.mjs will run file 36 again (it only fills blanks).
-- To undo Step 7 as well, run rollback/35_locations.sql after this.
BEGIN;
DELETE FROM public.schema_migrations WHERE filename = '36_backfill_variant_location.sql';
COMMIT;

-- Undoes 35_locations.sql. It lives in rollback/ so migrate.mjs never picks it up.
--
-- It REFUSES to run once branches are really in use (a second branch, or someone's home branch),
-- because dropping the columns would lose where each sale and stock movement happened.
-- If later migrations that build on branches are applied, roll those back first.
--
-- It also removes the history row. Without that, migrate.mjs would think file 35 is still
-- applied and would never apply it again.
BEGIN;
-- Same locking pattern as 35_ itself, so sales in progress are not thrown out by a deadlock.
DO $$
BEGIN
  FOR attempt IN 1..60 LOOP
    BEGIN
      SET LOCAL lock_timeout = '90ms';
      LOCK TABLE shop, variant, staff, sale, sale_line, shift, cash_out, stock_movement, writeoff_request IN ACCESS EXCLUSIVE MODE;
      RETURN;
    EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
      PERFORM pg_sleep(0.2);
    END;
  END LOOP;
  RAISE EXCEPTION 'The app was too busy to lock the tables. Nothing was changed: run it again at a quieter time.'
    USING ERRCODE = '55P03';
END $$;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
  IF to_regclass('public.location') IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM location WHERE NOT is_default) OR EXISTS (SELECT 1 FROM staff WHERE location_id IS NOT NULL) THEN
      RAISE EXCEPTION 'Branches are in use (a second branch or a home branch exists). Rolling back would lose where things happened. Nothing was changed.';
    END IF;
  END IF;
END $$;

DROP TRIGGER IF EXISTS fill_variant ON writeoff_request;
DROP TRIGGER IF EXISTS fill_variant ON stock_movement;
DROP TRIGGER IF EXISTS fill_variant ON sale_line;
DROP TRIGGER IF EXISTS fill_location ON stock_movement;
DROP TRIGGER IF EXISTS fill_location ON cash_out;
DROP TRIGGER IF EXISTS fill_location ON shift;
DROP TRIGGER IF EXISTS fill_location ON sale;
DROP FUNCTION IF EXISTS trg_fill_variant();
DROP FUNCTION IF EXISTS trg_fill_location();
DROP INDEX IF EXISTS stock_movement_variant_loc_idx, stock_movement_loc_time_idx, sale_loc_time_idx, shift_location_idx,
                     cash_out_loc_time_idx, sale_line_variant_idx, writeoff_request_variant_idx;
ALTER TABLE staff            DROP CONSTRAINT IF EXISTS staff_location_fk;
ALTER TABLE sale             DROP CONSTRAINT IF EXISTS sale_location_fk;
ALTER TABLE shift            DROP CONSTRAINT IF EXISTS shift_location_fk;
ALTER TABLE cash_out         DROP CONSTRAINT IF EXISTS cash_out_location_fk;
ALTER TABLE stock_movement   DROP CONSTRAINT IF EXISTS stock_movement_location_fk,
                             DROP CONSTRAINT IF EXISTS stock_movement_variant_fk,
                             DROP CONSTRAINT IF EXISTS stock_movement_variant_prod_fk;
ALTER TABLE writeoff_request DROP CONSTRAINT IF EXISTS writeoff_request_variant_fk,
                             DROP CONSTRAINT IF EXISTS writeoff_request_variant_prod_fk;
ALTER TABLE sale_line        DROP CONSTRAINT IF EXISTS sale_line_variant_prod_fk;
ALTER TABLE staff            DROP COLUMN IF EXISTS location_id;
ALTER TABLE sale             DROP COLUMN IF EXISTS location_id;
ALTER TABLE shift            DROP COLUMN IF EXISTS location_id;
ALTER TABLE cash_out         DROP COLUMN IF EXISTS location_id;
ALTER TABLE stock_movement   DROP COLUMN IF EXISTS location_id, DROP COLUMN IF EXISTS variant_id;
ALTER TABLE sale_line        DROP COLUMN IF EXISTS variant_id;
ALTER TABLE writeoff_request DROP COLUMN IF EXISTS variant_id;
DROP TRIGGER IF EXISTS shop_default_location ON shop;
DROP FUNCTION IF EXISTS trg_shop_default_location();
DROP TABLE IF EXISTS location;
DROP FUNCTION IF EXISTS trg_location_default_present();
DROP FUNCTION IF EXISTS trg_location_no_move();

DELETE FROM public.schema_migrations WHERE filename = '35_locations.sql';
COMMIT;

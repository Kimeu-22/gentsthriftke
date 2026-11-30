-- 36_backfill_variant_location.sql
-- Fill variant_id and location_id on rows saved before 35_locations.sql, then check every old row
-- against the foreign keys 35_ added NOT VALID. Only empty columns are filled; nothing else changes.
-- It never guesses: if a branch or variant is not certain, it stops and changes nothing.
-- Safe to re-run. Check first with preflight/36_backfill_variant_location.sql.
BEGIN;

-- Take every lock first, in short attempts, so sales in progress are not thrown out by a deadlock
-- (see 35_). EXCLUSIVE mode lets the app keep reading; saving waits until this file commits, including
-- the "lock this sale" step a void starts with.
DO $$
BEGIN
  FOR attempt IN 1..60 LOOP
    BEGIN
      SET LOCAL lock_timeout = '90ms';
      LOCK TABLE sale, sale_line, shift, cash_out, stock_movement, writeoff_request IN EXCLUSIVE MODE;
      RETURN;
    EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
      PERFORM pg_sleep(0.2);       -- the locks taken in this attempt are released here; let waiting requests through
    END;
  END LOOP;
  RAISE EXCEPTION 'The app was too busy to lock the tables. Nothing was changed: run it again at a quieter time.'
    USING ERRCODE = '55P03';
END $$;
SET LOCAL lock_timeout = '5s';

-- ------------------------------------------------------------ stop before changing anything if the answer is not certain
DO $$
DECLARE v_bad text;
BEGIN
  -- Old rows do not say where they happened. With one branch there is only one answer; with more there is not.
  SELECT string_agg(DISTINCT s.name, ', ') INTO v_bad
    FROM (          SELECT shop_id FROM sale           WHERE location_id IS NULL
          UNION ALL SELECT shop_id FROM shift          WHERE location_id IS NULL
          UNION ALL SELECT shop_id FROM cash_out       WHERE location_id IS NULL
          UNION ALL SELECT shop_id FROM stock_movement WHERE location_id IS NULL) x
    JOIN shop s ON s.id = x.shop_id
   WHERE (SELECT count(*) FROM location l WHERE l.shop_id = x.shop_id) > 1;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'These shops have more than one branch and older records with none: %. Which branch they belong to must be decided first. Nothing was changed.', v_bad
      USING ERRCODE = '23514';
  END IF;

  -- Likewise a variant: certain only when the product has exactly one.
  SELECT string_agg(DISTINCT p.name, ', ') INTO v_bad
    FROM (          SELECT product_id FROM sale_line        WHERE variant_id IS NULL
          UNION ALL SELECT product_id FROM stock_movement   WHERE variant_id IS NULL
          UNION ALL SELECT product_id FROM writeoff_request WHERE variant_id IS NULL) x
    JOIN product p ON p.id = x.product_id
   WHERE (SELECT count(*) FROM variant v WHERE v.product_id = x.product_id) <> 1;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'These products have older records and not exactly one variant: %. Which variant they were must be decided first. Nothing was changed.', v_bad
      USING ERRCODE = '23514';
  END IF;
END $$;

-- Filling in a blank is not a person editing a sale, and a cash-out's other columns stay locked
-- because both guards are back on before this transaction ends.
ALTER TABLE sale     DISABLE TRIGGER audit_sale;
ALTER TABLE cash_out DISABLE TRIGGER cash_out_immutable;

-- ONE update per table. A second update of a row in the same transaction would make PostgreSQL re-check
-- every link on it, not only the new ones, which takes more locks than this needs.

-- ------------------------------------------------------------ branch: the shop's only one (checked above)
UPDATE sale     x SET location_id = l.id FROM location l WHERE x.location_id IS NULL AND l.shop_id = x.shop_id AND l.is_default;
UPDATE shift    x SET location_id = l.id FROM location l WHERE x.location_id IS NULL AND l.shop_id = x.shop_id AND l.is_default;
UPDATE cash_out x SET location_id = l.id FROM location l WHERE x.location_id IS NULL AND l.shop_id = x.shop_id AND l.is_default;

-- ------------------------------------------------------------ stock: branch and variant together
-- Stock moved by a sale is at the sale's branch (filled just above), the same rule 35_ uses.
UPDATE stock_movement m
   SET location_id = COALESCE(m.location_id,
         (SELECT s.location_id FROM sale s WHERE s.id = m.sale_id AND s.shop_id = m.shop_id),
         (SELECT l.id FROM location l WHERE l.shop_id = m.shop_id AND l.is_default)),
       variant_id  = COALESCE(m.variant_id, (SELECT v.id FROM variant v WHERE v.product_id = m.product_id))
 WHERE m.location_id IS NULL OR m.variant_id IS NULL;

UPDATE sale_line x        SET variant_id = v.id FROM variant v WHERE x.variant_id IS NULL AND v.product_id = x.product_id;
UPDATE writeoff_request x SET variant_id = v.id FROM variant v WHERE x.variant_id IS NULL AND v.product_id = x.product_id;

ALTER TABLE cash_out ENABLE TRIGGER cash_out_immutable;
ALTER TABLE sale     ENABLE TRIGGER audit_sale;

-- ------------------------------------------------------------ prove the result before saving it
DO $$
DECLARE v_left bigint; v_split bigint;
BEGIN
  SELECT (SELECT count(*) FROM sale             WHERE location_id IS NULL)
       + (SELECT count(*) FROM shift            WHERE location_id IS NULL)
       + (SELECT count(*) FROM cash_out         WHERE location_id IS NULL)
       + (SELECT count(*) FROM stock_movement   WHERE location_id IS NULL OR variant_id IS NULL)
       + (SELECT count(*) FROM sale_line        WHERE variant_id IS NULL)
       + (SELECT count(*) FROM writeoff_request WHERE variant_id IS NULL) INTO v_left;
  IF v_left > 0 THEN
    RAISE EXCEPTION '% older record(s) could not be filled in. Nothing was changed.', v_left USING ERRCODE = '23514';
  END IF;
  SELECT count(*) INTO v_split
    FROM stock_movement m JOIN sale s ON s.id = m.sale_id
   WHERE m.reason IN ('sale', 'sale_void') AND m.location_id <> s.location_id;
  IF v_split > 0 THEN
    RAISE EXCEPTION '% stock movement(s) are at a different branch from their sale. Nothing was changed.', v_split USING ERRCODE = '23514';
  END IF;
END $$;

-- ------------------------------------------------------------ now check every old row against the new foreign keys
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT conrelid::regclass::text AS tbl, conname FROM pg_constraint
           WHERE NOT convalidated AND conname IN (
             'staff_location_fk', 'sale_location_fk', 'shift_location_fk', 'cash_out_location_fk',
             'stock_movement_location_fk', 'stock_movement_variant_fk', 'stock_movement_variant_prod_fk',
             'writeoff_request_variant_fk', 'writeoff_request_variant_prod_fk', 'sale_line_variant_prod_fk')
  LOOP
    EXECUTE format('ALTER TABLE %s VALIDATE CONSTRAINT %I', r.tbl, r.conname);
  END LOOP;
END $$;

COMMIT;

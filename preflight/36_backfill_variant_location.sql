-- ============================================================================
-- Read-only check for 36_backfill_variant_location.sql. Run it BEFORE applying that file.
--   psql "$ADMIN_DATABASE_URL" -X -P pager=off -f preflight/36_backfill_variant_location.sql
-- It only reads. It lives in preflight/ so migrate.mjs never picks it up.
-- A row marked STOP means: do not apply, find out why first.
-- ============================================================================
SELECT to_regclass('public.location') IS NULL AS no_branches \gset
\if :no_branches
  \echo 'STOP: file 35 (branches) is not applied to this database yet. Nothing else was checked.'
  \quit
\endif

BEGIN READ ONLY;
WITH no_branch AS (
            SELECT 'sales' AS what, shop_id FROM sale           WHERE location_id IS NULL
  UNION ALL SELECT 'shifts',          shop_id FROM shift          WHERE location_id IS NULL
  UNION ALL SELECT 'cash-outs',       shop_id FROM cash_out       WHERE location_id IS NULL
  UNION ALL SELECT 'stock movements', shop_id FROM stock_movement WHERE location_id IS NULL
), no_variant AS (
            SELECT 'sale lines' AS what, product_id FROM sale_line        WHERE variant_id IS NULL
  UNION ALL SELECT 'stock movements',      product_id FROM stock_movement   WHERE variant_id IS NULL
  UNION ALL SELECT 'write-off requests',   product_id FROM writeoff_request WHERE variant_id IS NULL
), other_shop AS (
  -- records that point at another shop's product; the new links would then cross shops
            SELECT 'sale line' AS what FROM sale_line l JOIN sale s ON s.id = l.sale_id JOIN product p ON p.id = l.product_id
             WHERE s.shop_id <> p.shop_id
  UNION ALL SELECT 'stock movement' FROM stock_movement m JOIN product p ON p.id = m.product_id WHERE m.shop_id <> p.shop_id
  UNION ALL SELECT 'write-off request' FROM writeoff_request w JOIN product p ON p.id = w.product_id WHERE w.shop_id <> p.shop_id
), stops AS (
  SELECT 'shop "' || s.name || '" has more than one branch and older records with none' AS why
    FROM shop s
   WHERE s.id IN (SELECT shop_id FROM no_branch) AND (SELECT count(*) FROM location l WHERE l.shop_id = s.id) > 1
  UNION ALL
  SELECT 'product "' || p.name || '" has older records and ' || (SELECT count(*) FROM variant v WHERE v.product_id = p.id) || ' variants'
    FROM product p
   WHERE p.id IN (SELECT product_id FROM no_variant) AND (SELECT count(*) FROM variant v WHERE v.product_id = p.id) <> 1
  UNION ALL
  SELECT count(*) || ' ' || what || '(s) point at another shop''s product' FROM other_shop GROUP BY what
)
SELECT section, detail FROM (
  SELECT 1 AS n, 'server' AS section,
         'PostgreSQL ' || current_setting('server_version') || ', connected as ' || current_user AS detail
  UNION ALL
  SELECT 2, 'will get a branch', what || ': ' || count(*) FROM no_branch GROUP BY what
  UNION ALL
  SELECT 3, 'will get a variant', what || ': ' || count(*) FROM no_variant GROUP BY what
  UNION ALL
  SELECT 4, 'STOP', why FROM stops
  UNION ALL
  SELECT 5, 'result',
         CASE WHEN EXISTS (SELECT 1 FROM schema_migrations WHERE filename = '36_backfill_variant_location.sql') THEN 'File 36 is already applied.'
              WHEN EXISTS (SELECT 1 FROM stops) THEN 'DO NOT APPLY: see the STOP rows.'
              WHEN NOT EXISTS (SELECT 1 FROM no_branch) AND NOT EXISTS (SELECT 1 FROM no_variant) THEN 'OK to apply. Nothing is empty, so it will only check the links.'
              ELSE 'OK to apply.' END
) AS report
ORDER BY n, detail;
ROLLBACK;

-- ============================================================================
-- Read-only preview of 33_backfill_catalogue.sql. Run it BEFORE applying that file.
--   psql "$ADMIN_DATABASE_URL" -P pager=off -f preflight/33_backfill_catalogue.sql
-- It only reads. It shows what the migration will create, so you can check the names.
-- It lives in preflight/ so migrate.mjs never picks it up.
-- Rows marked STOP mean: do not apply, find out why first.
-- ============================================================================
BEGIN READ ONLY;
WITH typed AS (
  SELECT shop_id, btrim(category) AS spelling, created_at FROM product WHERE btrim(category) <> ''
), spellings AS (
  SELECT shop_id, spelling, count(*) AS products,
         row_number() OVER (PARTITION BY shop_id, lower(spelling)
                            ORDER BY count(*) DESC, min(created_at), spelling COLLATE "C") AS choice
    FROM typed GROUP BY shop_id, spelling
), chosen AS (
  SELECT s.shop_id, lower(s.spelling) AS key,
         max(CASE WHEN s.choice = 1 THEN CASE WHEN s.spelling = lower(s.spelling)
                  THEN upper(left(s.spelling, 1)) || substr(s.spelling, 2) ELSE s.spelling END END) AS name,
         sum(s.products) AS products,
         string_agg('"' || s.spelling || '" x' || s.products, ', ' ORDER BY s.choice) AS typed_as
    FROM spellings s GROUP BY s.shop_id, lower(s.spelling)
)
SELECT section, shop, detail FROM (
  SELECT 1 AS n, 'totals' AS section, sh.name AS shop,
         count(p.*) || ' products, each gets one variant (' || count(p.*) FILTER (WHERE NOT p.active) || ' switched off)' AS detail
    FROM shop sh JOIN product p ON p.shop_id = sh.id GROUP BY sh.name
  UNION ALL
  SELECT 2, 'category to create', sh.name, c.name || '  (' || c.products || ' products; typed as ' || c.typed_as || ')'
    FROM chosen c JOIN shop sh ON sh.id = c.shop_id
  UNION ALL
  SELECT 3, 'no category', sh.name, p.name || ' has an empty category, so it gets none'
    FROM product p JOIN shop sh ON sh.id = p.shop_id WHERE btrim(p.category) = ''
  UNION ALL
  SELECT 4, 'repeated SKU', sh.name, lower(btrim(p.sku)) || ' is on ' || count(*) || ' products; only the oldest variant keeps it'
    FROM product p JOIN shop sh ON sh.id = p.shop_id WHERE p.sku IS NOT NULL
   GROUP BY sh.name, lower(btrim(p.sku)) HAVING count(*) > 1
  UNION ALL
  -- The option and variant tables come from files 31 and 32. On a database that does not have them
  -- yet, nothing can be affected, so they are only read when they exist (the query is held as text).
  SELECT 5, 'STOP', 'all shops', bad || ' product(s) already use options but have no variant; the migration would fail'
    FROM (SELECT CASE
            WHEN to_regclass('public.product_option') IS NULL OR to_regclass('public.variant') IS NULL THEN 0
            ELSE (xpath('/row/n/text()', query_to_xml(
                   'SELECT count(*) AS n FROM public.product p
                     WHERE EXISTS (SELECT 1 FROM public.product_option o WHERE o.product_id = p.id)
                       AND NOT EXISTS (SELECT 1 FROM public.variant v WHERE v.product_id = p.id)',
                   false, true, '')))[1]::text::int
          END AS bad) checked
   WHERE bad > 0
) report ORDER BY n, shop, detail;
ROLLBACK;

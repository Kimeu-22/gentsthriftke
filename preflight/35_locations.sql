-- ============================================================================
-- Read-only check for 35_locations.sql. Run it BEFORE applying that file.
--   psql "$ADMIN_DATABASE_URL" -X -P pager=off -f preflight/35_locations.sql
-- It only reads. It lives in preflight/ so migrate.mjs never picks it up.
-- A row marked STOP means: do not apply, find out why first.
-- ============================================================================
BEGIN READ ONLY;
WITH counts AS (
  SELECT p.id, p.name, count(v.id) AS variants
    FROM product p LEFT JOIN variant v ON v.product_id = p.id
   GROUP BY p.id, p.name
)
SELECT section, detail FROM (
  SELECT 1 AS n, 'server' AS section,
         'PostgreSQL ' || current_setting('server_version') || ', connected as ' || current_user AS detail
  UNION ALL
  SELECT 2, 'will get a default branch called Main', (SELECT count(*) FROM shop)::text || ' shop(s)'
  UNION ALL
  SELECT 3, 'products with exactly one variant', count(*) FILTER (WHERE variants = 1)::text || ' of ' || count(*)::text FROM counts
  UNION ALL
  SELECT 4, 'STOP', 'product "' || name || '" has ' || variants || ' variants. After file 35 the app could not sell or restock it.'
    FROM counts WHERE variants > 1
  UNION ALL
  SELECT 4, 'STOP', 'a table called location already exists, and file 35 is not recorded as applied.'
   WHERE to_regclass('public.location') IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM schema_migrations WHERE filename = '35_locations.sql')
  UNION ALL
  SELECT 5, 'result',
         CASE WHEN EXISTS (SELECT 1 FROM schema_migrations WHERE filename = '35_locations.sql') THEN 'File 35 is already applied.'
              WHEN EXISTS (SELECT 1 FROM counts WHERE variants > 1) OR to_regclass('public.location') IS NOT NULL
              THEN 'DO NOT APPLY: see the STOP rows.'
              ELSE 'OK to apply.' END
) AS report
ORDER BY n, detail;
ROLLBACK;

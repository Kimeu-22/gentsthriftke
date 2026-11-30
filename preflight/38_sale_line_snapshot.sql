-- ============================================================================
-- Read-only check for 38_sale_line_snapshot.sql. Run it BEFORE applying that file.
--   psql "$ADMIN_DATABASE_URL" -X -P pager=off -f preflight/38_sale_line_snapshot.sql
-- It only reads. It lives in preflight/ so migrate.mjs never picks it up.
-- A row marked STOP means: do not apply, find out why first.
-- A row marked LOOK is not a fault, but read it before applying: it cannot be told apart afterwards.
-- ============================================================================
SELECT NOT EXISTS (SELECT 1 FROM schema_migrations WHERE filename = '36_backfill_variant_location.sql') AS no_36 \gset
\if :no_36
  \echo 'STOP: file 36 (older records get a variant) is not applied to this database yet. Nothing else was checked.'
  \quit
\endif

BEGIN READ ONLY;
WITH waiting AS (
  -- to_jsonb() so this also works before the column exists
  SELECT l.id, l.product_id, l.variant_id, s.created_at AS saved_at
    FROM sale_line l JOIN sale s ON s.id = l.sale_id
   WHERE to_jsonb(l) ->> 'product_name' IS NULL
), renamed AS (
  -- lines saved before someone changed that product's name or category: they will show the NEW one
  SELECT DISTINCT w.id, w.product_id
    FROM waiting w
    JOIN audit_log a ON a.table_name = 'product' AND a.row_id = w.product_id::text AND a.action = 'UPDATE' AND a.at > w.saved_at
   WHERE a.before ->> 'name' IS DISTINCT FROM a.after ->> 'name'
      OR a.before ->> 'category' IS DISTINCT FROM a.after ->> 'category'
)
SELECT section, detail FROM (
  SELECT 1 AS n, 'server' AS section,
         'PostgreSQL ' || current_setting('server_version') || ', connected as ' || current_user AS detail
  UNION ALL
  SELECT 2, 'sale lines to be given a name', (SELECT count(*) FROM waiting)::text || ' of ' || (SELECT count(*) FROM sale_line)::text
  UNION ALL
  SELECT 3, 'LOOK', r.lines || ' older line(s) of "' || p.name || '" were saved before its name or category was changed. They will show today''s.'
    FROM (SELECT product_id, count(*) AS lines FROM renamed GROUP BY product_id) r JOIN product p ON p.id = r.product_id
  UNION ALL
  SELECT 4, 'STOP', count(*) || ' sale line(s) have no variant. Find out why first.' FROM waiting WHERE variant_id IS NULL HAVING count(*) > 0
  UNION ALL
  SELECT 5, 'result',
         CASE WHEN EXISTS (SELECT 1 FROM schema_migrations WHERE filename = '38_sale_line_snapshot.sql') THEN 'File 38 is already applied.'
              WHEN EXISTS (SELECT 1 FROM waiting WHERE variant_id IS NULL) THEN 'DO NOT APPLY: see the STOP rows.'
              WHEN EXISTS (SELECT 1 FROM renamed) THEN 'OK to apply, after reading the LOOK rows.'
              ELSE 'OK to apply.' END
) AS report
ORDER BY n, detail;
ROLLBACK;

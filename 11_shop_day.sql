-- ============================================================================
-- GentsThriftKe — shop-day summary (owner only, read-only)
--
-- One figure set for one Nairobi calendar day, computed live from sale,
-- sale_line and payment. Safe to re-run: ADD COLUMN IF NOT EXISTS and
-- CREATE OR REPLACE, then idempotent REVOKE/GRANT. Single transaction.
--
-- Deliberately SECURITY INVOKER (unlike the sp_* functions): it runs as
-- gt_owner, so RLS applies as a second guard beneath the explicit
-- shop_id = current_shop() filters written below. sale_line has no shop_id
-- and no RLS, so it is only ever reached through a shop-filtered sale.
--
-- Money sources, chosen so nothing is counted twice:
--   * sales count/total   : sale + sale_line (never joined to payment)
--   * money in            : payment rows received that Nairobi day, on
--                           complete sales only
--   * voids               : sale.voided_at that Nairobi day
-- Expected cash uses shop.default_float as the opening float. There is no
-- counted-cash entry yet; that arrives in a later deploy.
-- ============================================================================

BEGIN;

ALTER TABLE shop
  ADD COLUMN IF NOT EXISTS default_float numeric(10,2) NOT NULL DEFAULT 0
  CHECK (default_float >= 0);

CREATE OR REPLACE FUNCTION fn_day_summary(p_date date DEFAULT NULL)
RETURNS jsonb
LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
WITH ctx AS (
  -- Zero rows here (no session, or not an owner) makes every later CTE and the
  -- final SELECT empty, so the function returns NULL instead of a summary.
  SELECT current_shop() AS shop_id,
         x.d,
         x.d::timestamp       AT TIME ZONE 'Africa/Nairobi' AS lo,
         (x.d + 1)::timestamp AT TIME ZONE 'Africa/Nairobi' AS hi
    FROM (SELECT COALESCE(p_date, (now() AT TIME ZONE 'Africa/Nairobi')::date) AS d) x
   WHERE EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND role = 'owner')
),
day_sales AS (
  SELECT s.id, COALESCE(SUM(l.qty * l.unit_price), 0) AS total
    FROM ctx
    JOIN sale s ON s.shop_id = ctx.shop_id
               AND s.status = 'complete'
               AND s.occurred_at >= ctx.lo AND s.occurred_at < ctx.hi
    LEFT JOIN sale_line l ON l.sale_id = s.id
   GROUP BY s.id
),
owed AS (
  -- Balance now (all payments to date), per sale, never negative.
  SELECT ds.id, GREATEST(ds.total - COALESCE(pp.paid, 0), 0) AS balance
    FROM day_sales ds
    LEFT JOIN LATERAL (SELECT SUM(p.amount) AS paid
                         FROM payment p WHERE p.sale_id = ds.id) pp ON true
),
pay AS (
  SELECT method, is_debt, SUM(amount) AS amt
    FROM (SELECT p.method, p.amount, (s.occurred_at < ctx.lo) AS is_debt
            FROM ctx
            JOIN payment p ON p.shop_id = ctx.shop_id
                          AND p.received_at >= ctx.lo AND p.received_at < ctx.hi
            JOIN sale s    ON s.id = p.sale_id
                          AND s.shop_id = ctx.shop_id
                          AND s.status = 'complete') q
   GROUP BY method, is_debt
),
m AS (
  SELECT COALESCE(SUM(amt) FILTER (WHERE method = 'cash'  AND NOT is_debt), 0) AS n_cash,
         COALESCE(SUM(amt) FILTER (WHERE method = 'mpesa' AND NOT is_debt), 0) AS n_mpesa,
         COALESCE(SUM(amt) FILTER (WHERE method = 'bank'  AND NOT is_debt), 0) AS n_bank,
         COALESCE(SUM(amt) FILTER (WHERE method = 'cash'  AND is_debt), 0)     AS d_cash,
         COALESCE(SUM(amt) FILTER (WHERE method = 'mpesa' AND is_debt), 0)     AS d_mpesa,
         COALESCE(SUM(amt) FILTER (WHERE method = 'bank'  AND is_debt), 0)     AS d_bank
    FROM pay
),
st AS (SELECT COUNT(*) AS n, COALESCE(SUM(total), 0) AS total FROM day_sales),
ow AS (SELECT COUNT(*) FILTER (WHERE balance > 0) AS n,
              COALESCE(SUM(balance), 0)           AS amt FROM owed),
item_units AS (
  SELECT pr.name, SUM(l.qty)::int AS units
    FROM day_sales ds
    JOIN sale_line l ON l.sale_id = ds.id
    JOIN product pr  ON pr.id = l.product_id
   GROUP BY pr.name
),
top5 AS (SELECT name, units FROM item_units ORDER BY units DESC, name LIMIT 5),
un AS (SELECT COALESCE(SUM(units), 0)::int AS units FROM item_units),
vd AS (
  SELECT COUNT(*) AS n, COALESCE(SUM(v.total), 0) AS val
    FROM ctx
    JOIN sale s ON s.shop_id = ctx.shop_id AND s.status = 'void'
               AND s.voided_at >= ctx.lo AND s.voided_at < ctx.hi
    LEFT JOIN LATERAL (SELECT SUM(l.qty * l.unit_price) AS total
                         FROM sale_line l WHERE l.sale_id = s.id) v ON true
),
fl AS (
  SELECT COALESCE((SELECT sh.default_float FROM shop sh WHERE sh.id = ctx.shop_id), 0) AS f
    FROM ctx
)
SELECT jsonb_build_object(
  'date',     to_char(ctx.d, 'YYYY-MM-DD'),
  'timezone', 'Africa/Nairobi',
  'sales',    jsonb_build_object('count', st.n, 'total', st.total),
  'money_in', jsonb_build_object(
    'new_sales', jsonb_build_object(
      'cash', m.n_cash, 'mpesa', m.n_mpesa, 'bank', m.n_bank,
      'total', m.n_cash + m.n_mpesa + m.n_bank),
    'debts_collected', jsonb_build_object(
      'cash', m.d_cash, 'mpesa', m.d_mpesa, 'bank', m.d_bank,
      'total', m.d_cash + m.d_mpesa + m.d_bank),
    'all', jsonb_build_object(
      'cash',  m.n_cash  + m.d_cash,
      'mpesa', m.n_mpesa + m.d_mpesa,
      'bank',  m.n_bank  + m.d_bank,
      'total', m.n_cash + m.n_mpesa + m.n_bank + m.d_cash + m.d_mpesa + m.d_bank)),
  'credit_owed', jsonb_build_object('count', ow.n, 'amount', ow.amt),
  'items', jsonb_build_object(
    'units', un.units,
    'top', COALESCE((SELECT jsonb_agg(jsonb_build_object('name', t5.name, 'units', t5.units)
                                      ORDER BY t5.units DESC, t5.name)
                       FROM top5 t5), '[]'::jsonb)),
  'voids', jsonb_build_object('count', vd.n, 'value', vd.val),
  'cash', jsonb_build_object(
    'opening_float', fl.f,
    'cash_in',       m.n_cash + m.d_cash,
    'expected',      fl.f + m.n_cash + m.d_cash,
    'float_source',  'shop_default')
)
FROM ctx CROSS JOIN st CROSS JOIN ow CROSS JOIN un CROSS JOIN vd CROSS JOIN m CROSS JOIN fl;
$$;

-- New functions default to EXECUTE for PUBLIC; take it away, owner only.
REVOKE ALL ON FUNCTION fn_day_summary(date) FROM PUBLIC, gt_attendant;
GRANT EXECUTE ON FUNCTION fn_day_summary(date) TO gt_owner;

COMMIT;

-- ============================================================================
-- GentsThriftKe -- discounts on a sale.
--
-- A discount is money the customer was NOT charged. It is stored on the sale itself
-- (sale.discount, with a reason), never as a payment (that would inflate cash and the till
-- count) and never as a debt. Everything that used to add up qty x unit_price now
-- subtracts the discount, so "sales total" means what the customer was charged:
--   v_sale_totals (-> debtors, dashboard, month P&L, day sales list), fn_day_core (day summary),
--   fn_report_head / fn_report_core (owner reports). fn_report (17_) is not touched.
-- Gross profit therefore falls by the discount, and the debt roll-forward identity still holds
-- because the debt side and the totals use the same net figure. Top items / categories still
-- show list-price revenue (the discount belongs to the whole sale).
--
-- sp_record_sale gains two optional arguments at the end, so an old phone that queued a sale
-- before this release (no discount in the payload) replays as discount 0.
--
-- A discount at the till is not the only case: sometimes a balance is already on the books
-- (recorded as owed) and turns out to have been a discount all along. sp_waive_debt (owner
-- only) moves some or all of that balance into sale.discount, with a reason, recorded in
-- debt_waiver -- never a payment, never a blanket "every KES X owed is a discount" guess.
--
-- These functions are copied from 06_/14_/15_ with the discount added: never re-run those
-- files after this one on a live database. Safe to re-run this file.
-- ============================================================================
BEGIN;

ALTER TABLE sale ADD COLUMN IF NOT EXISTS discount numeric(10,2) NOT NULL DEFAULT 0 CHECK (discount >= 0);
ALTER TABLE sale ADD COLUMN IF NOT EXISTS discount_reason text;
ALTER TABLE sale DROP CONSTRAINT IF EXISTS sale_discount_has_reason;
ALTER TABLE sale ADD CONSTRAINT sale_discount_has_reason CHECK (discount = 0 OR discount_reason IS NOT NULL);

CREATE OR REPLACE VIEW v_sale_totals AS
SELECT s.id AS sale_id,
       s.occurred_at,
       s.staff_id,
       s.shift_id,
       s.customer_name,
       s.customer_phone,
       s.status,
       COALESCE(l.total, 0) - s.discount         AS total,      -- what the customer was charged
       COALESCE(l.cost, 0)                        AS cost_of_goods,
       COALESCE(l.total, 0) - s.discount - COALESCE(l.cost, 0) AS gross_profit,
       COALESCE(p.paid, 0)                        AS paid,
       GREATEST(COALESCE(l.total,0) - s.discount - COALESCE(p.paid,0), 0) AS balance,
       s.discount                                 AS discount          -- appended last: CREATE OR REPLACE VIEW may only add columns at the end
FROM sale s
LEFT JOIN (SELECT sale_id, SUM(qty*unit_price) AS total, SUM(qty*unit_cost) AS cost
           FROM sale_line GROUP BY sale_id) l ON l.sale_id = s.id
LEFT JOIN (SELECT sale_id, SUM(amount) AS paid
           FROM payment GROUP BY sale_id) p ON p.sale_id = s.id
WHERE s.shop_id = current_shop();

CREATE OR REPLACE FUNCTION fn_day_core(p_shop uuid, p_date date DEFAULT NULL)
RETURNS jsonb
LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
WITH ctx AS (
  -- One row for the shop asked about, in that shop's own timezone. A shop this
  -- caller cannot see (row-level security) gives zero rows, so the result is NULL.
  SELECT sh.id AS shop_id, x.d, sh.timezone AS tz,
         x.d::timestamp       AT TIME ZONE sh.timezone AS lo,
         (x.d + 1)::timestamp AT TIME ZONE sh.timezone AS hi
    FROM shop sh
    CROSS JOIN LATERAL (SELECT COALESCE(p_date, (now() AT TIME ZONE sh.timezone)::date) AS d) x
   WHERE sh.id = p_shop
),
day_sales AS (
  SELECT s.id, COALESCE(SUM(l.qty * l.unit_price), 0) - s.discount AS total, s.discount AS disc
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
st AS (SELECT COUNT(*) AS n, COALESCE(SUM(total), 0) AS total, COALESCE(SUM(disc), 0) AS disc,
              COUNT(*) FILTER (WHERE disc > 0) AS disc_n FROM day_sales),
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
    LEFT JOIN LATERAL (SELECT SUM(l.qty * l.unit_price) - s.discount AS total
                         FROM sale_line l WHERE l.sale_id = s.id) v ON true
),
fl AS (
  SELECT COALESCE((SELECT sh.default_float FROM shop sh WHERE sh.id = ctx.shop_id), 0) AS f
    FROM ctx
),
vc AS (
  -- cash received that day on sales that are void NOW (the cash came in; a refund is a separate cash_out)
  SELECT COALESCE(SUM(p.amount), 0) AS amt
    FROM ctx
    JOIN payment p ON p.shop_id = ctx.shop_id AND p.method = 'cash'
                  AND p.received_at >= ctx.lo AND p.received_at < ctx.hi
    JOIN sale s    ON s.id = p.sale_id AND s.shop_id = ctx.shop_id AND s.status = 'void'
),
co AS (
  SELECT COALESCE(SUM(c.amount), 0) AS total,
         COALESCE(SUM(c.amount) FILTER (WHERE c.reason = 'refund'), 0) AS refunds,
         COUNT(c.id) AS n
    FROM ctx
    JOIN cash_out c ON c.shop_id = ctx.shop_id AND c.occurred_at >= ctx.lo AND c.occurred_at < ctx.hi
),
sd AS (
  SELECT s2.counted_cash, s2.counted_at, (SELECT name FROM staff WHERE id = s2.counted_by) AS by_name
    FROM ctx JOIN shop_day s2 ON s2.shop_id = ctx.shop_id AND s2.day = ctx.d
)
SELECT jsonb_build_object(
  'date',     to_char(ctx.d, 'YYYY-MM-DD'),
  'timezone', ctx.tz,
  'sales',    jsonb_build_object('count', st.n, 'total', st.total, 'discounts', st.disc, 'discount_count', st.disc_n),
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
    'opening_float',  fl.f,
    'cash_in',        m.n_cash + m.d_cash,
    'voided_cash_in', vc.amt,
    'cash_out',       co.total,
    'refunds',        co.refunds,
    'cash_out_count', co.n,
    'expected',       fl.f + m.n_cash + m.d_cash + vc.amt - co.total,
    'float_source',   'shop_default'),
  -- The attendant's count of the till and the variance against expected cash. NULL until counted.
  'count', (SELECT CASE WHEN sd.counted_cash IS NULL THEN NULL ELSE jsonb_build_object(
      'counted_cash',    sd.counted_cash,
      'counted_at',      sd.counted_at,
      'counted_by_name', sd.by_name,
      'variance',        sd.counted_cash - (fl.f + m.n_cash + m.d_cash + vc.amt - co.total)) END
    FROM sd)
)
FROM ctx CROSS JOIN st CROSS JOIN ow CROSS JOIN un CROSS JOIN vd CROSS JOIN m CROSS JOIN fl CROSS JOIN vc CROSS JOIN co;
$$;

CREATE OR REPLACE FUNCTION fn_report_head(p_shop uuid, p_lo timestamptz, p_hi timestamptz,
                                          p_from date, p_to date)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
WITH ps AS (
  SELECT COALESCE(t.total,0) - s.discount AS total, COALESCE(t.cost,0) AS cost, COALESCE(t.units,0) AS units
    FROM sale s
    LEFT JOIN LATERAL (SELECT SUM(l.qty*l.unit_price) AS total, SUM(l.qty*l.unit_cost) AS cost,
                              SUM(l.qty) AS units FROM sale_line l WHERE l.sale_id = s.id) t ON true
   WHERE s.shop_id = p_shop AND s.status = 'complete'
     AND s.occurred_at >= p_lo AND s.occurred_at < p_hi),
mi AS (
  SELECT COALESCE(SUM(p.amount),0) AS amt
    FROM payment p JOIN sale s ON s.id = p.sale_id AND s.shop_id = p_shop AND s.status = 'complete'
   WHERE p.shop_id = p_shop AND p.received_at >= p_lo AND p.received_at < p_hi),
bl AS (
  SELECT COALESCE(SUM(b.amount),0) AS amt FROM bill b
   WHERE b.shop_id = p_shop AND b.period >= p_from AND b.period <= p_to)
SELECT jsonb_build_object(
  'sales_total',  (SELECT COALESCE(SUM(total),0) FROM ps),
  'orders',       (SELECT COUNT(*) FROM ps),
  'units',        (SELECT COALESCE(SUM(units),0)::int FROM ps),
  'gross_profit', (SELECT COALESCE(SUM(total-cost),0) FROM ps),
  'money_in',     (SELECT amt FROM mi),
  'bills',        (SELECT amt FROM bl),
  'net_savings',  (SELECT COALESCE(SUM(total-cost),0) FROM ps) - (SELECT amt FROM bl));
$$;

CREATE OR REPLACE FUNCTION fn_report_core(p_shop uuid, p_from date, p_to date,
                                          p_prev_from date, p_prev_to date)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
WITH ctx AS (
  SELECT sh.id AS shop_id, sh.name, sh.timezone AS tz,
         p_from::timestamp        AT TIME ZONE sh.timezone AS lo,
         (p_to + 1)::timestamp    AT TIME ZONE sh.timezone AS hi,
         p_prev_from::timestamp   AT TIME ZONE sh.timezone AS plo,
         (p_prev_to + 1)::timestamp AT TIME ZONE sh.timezone AS phi
    FROM shop sh
   WHERE sh.id = p_shop AND p_from <= p_to AND p_to - p_from <= 366 AND p_prev_from <= p_prev_to
),
ps AS (   -- complete sales of the period, one row each
  SELECT s.id, s.staff_id, s.occurred_at, s.discount AS disc,
         COALESCE(t.total,0) - s.discount AS total, COALESCE(t.cost,0) AS cost, COALESCE(t.units,0) AS units,
         COALESCE(t.zcl,0) AS zcl, COALESCE(t.zrev,0) AS zrev
    FROM ctx
    JOIN sale s ON s.shop_id = ctx.shop_id AND s.status = 'complete'
               AND s.occurred_at >= ctx.lo AND s.occurred_at < ctx.hi
    LEFT JOIN LATERAL (SELECT SUM(l.qty*l.unit_price) AS total, SUM(l.qty*l.unit_cost) AS cost,
                              SUM(l.qty) AS units,
                              COUNT(*) FILTER (WHERE l.unit_cost = 0) AS zcl,
                              SUM(l.qty*l.unit_price) FILTER (WHERE l.unit_cost = 0) AS zrev
                         FROM sale_line l WHERE l.sale_id = s.id) t ON true
),
st AS (SELECT COUNT(*) AS n, COALESCE(SUM(total),0) AS total, COALESCE(SUM(units),0)::int AS units,
              COALESCE(SUM(total-cost),0) AS gp, COALESCE(SUM(zcl),0)::int AS zcl,
              COALESCE(SUM(zrev),0) AS zrev,
              COALESCE(SUM(disc),0) AS disc, COUNT(*) FILTER (WHERE disc > 0) AS disc_n FROM ps),
daily AS (
  SELECT g.d::date AS day, COALESCE(x.total,0) AS total, COALESCE(x.n,0) AS n
    FROM generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') g(d)
    LEFT JOIN (SELECT (ps.occurred_at AT TIME ZONE (SELECT tz FROM ctx))::date AS day,
                      SUM(ps.total) AS total, COUNT(*) AS n FROM ps GROUP BY 1) x ON x.day = g.d::date
),
pay AS (  -- same is_debt rule as fn_day_core: sale made before the window
  SELECT p.method, (s.occurred_at < ctx.lo) AS is_debt, SUM(p.amount) AS amt
    FROM ctx
    JOIN payment p ON p.shop_id = ctx.shop_id AND p.received_at >= ctx.lo AND p.received_at < ctx.hi
    JOIN sale s ON s.id = p.sale_id AND s.shop_id = ctx.shop_id AND s.status = 'complete'
   GROUP BY 1, 2
),
m AS (SELECT COALESCE(SUM(amt) FILTER (WHERE method='cash'),0)  AS cash,
             COALESCE(SUM(amt) FILTER (WHERE method='mpesa'),0) AS mpesa,
             COALESCE(SUM(amt) FILTER (WHERE method='bank'),0)  AS bank,
             COALESCE(SUM(amt) FILTER (WHERE NOT is_debt),0)    AS n_tot,
             COALESCE(SUM(amt) FILTER (WHERE is_debt),0)        AS d_tot,
             COALESCE(SUM(amt),0) AS tot FROM pay),
-- ---- debt roll-forward, "as of" instants lo and hi. A sale is live at T if it was
-- made before T and is complete now or was voided at/after T. Identity per sale:
--   start - cleared - voided + new_credit = end   (clamped, so overpayment cannot break it)
dsl AS (
  SELECT s.id, (s.occurred_at < ctx.lo) AS is_a,
         (s.status = 'complete' OR s.voided_at >= ctx.hi) AS live_hi,
         COALESCE(s.voided_at >= ctx.lo AND s.voided_at < ctx.hi, false) AS void_in,
         COALESCE(t.total,0) - s.discount AS total,
         COALESCE(pp.p_lo,0) AS paid_lo, COALESCE(pp.p_hi,0) AS paid_hi, COALESCE(pp.p_end,0) AS paid_end
    FROM ctx
    JOIN sale s ON s.shop_id = ctx.shop_id AND s.occurred_at < ctx.hi
               AND (s.status = 'complete' OR s.voided_at >= ctx.lo)
    LEFT JOIN LATERAL (SELECT SUM(l.qty*l.unit_price) AS total FROM sale_line l WHERE l.sale_id = s.id) t ON true
    LEFT JOIN LATERAL (
      SELECT SUM(p.amount) FILTER (WHERE p.received_at < ctx.lo) AS p_lo,
             SUM(p.amount) AS p_hi,
             SUM(p.amount) FILTER (WHERE p.received_at < LEAST(ctx.hi, COALESCE(s.voided_at, ctx.hi))) AS p_end
        FROM payment p WHERE p.sale_id = s.id AND p.shop_id = ctx.shop_id AND p.received_at < ctx.hi) pp ON true
),
dt AS (SELECT dsl.*, CASE WHEN is_a THEN GREATEST(total - paid_lo, 0) ELSE 0 END AS start_bal,
              GREATEST(total - paid_end, 0) AS bal_t, GREATEST(total - paid_hi, 0) AS bal_hi FROM dsl),
debt AS (
  SELECT COALESCE(SUM(start_bal),0)                                   AS owed_start,
         COALESCE(SUM(bal_hi)  FILTER (WHERE NOT is_a AND live_hi),0) AS new_credit,
         COALESCE(SUM(start_bal - bal_t) FILTER (WHERE is_a),0)       AS cleared,
         COALESCE(SUM(bal_t)   FILTER (WHERE is_a AND void_in),0)     AS voided,
         COALESCE(SUM(bal_hi)  FILTER (WHERE live_hi),0)              AS owed_end,
         COUNT(*) FILTER (WHERE live_hi AND bal_hi > 0)               AS debtors_end
    FROM dt),
bl AS (
  SELECT COALESCE(SUM(b.amount) FILTER (WHERE b.period >= p_from AND b.period <= p_to),0) AS accrued,
         COUNT(*) FILTER (WHERE b.period >= p_from AND b.period <= p_to) AS accrued_n,
         COALESCE(SUM(b.amount) FILTER (WHERE b.period >= p_from AND b.period <= p_to AND b.paid_at IS NULL),0) AS unpaid,
         COALESCE(SUM(b.amount) FILTER (WHERE b.paid_at >= ctx.lo AND b.paid_at < ctx.hi),0) AS paid_in
    FROM ctx JOIN bill b ON b.shop_id = ctx.shop_id
     AND ((b.period >= p_from AND b.period <= p_to) OR (b.paid_at >= ctx.lo AND b.paid_at < ctx.hi))
),
sm AS (   -- opening/closing units: set-based equivalent of SUM(fn_on_hand(product, as_of)), no per-product calls
  SELECT COALESCE(SUM(m.qty_delta) FILTER (WHERE m.occurred_at < ctx.lo),0)::int AS opening,
         COALESCE(SUM(m.qty_delta),0)::int AS closing
    FROM ctx JOIN stock_movement m ON m.shop_id = ctx.shop_id AND m.occurred_at < ctx.hi),
smr AS (
  SELECT m.reason, COALESCE(SUM(m.qty_delta) FILTER (WHERE m.qty_delta > 0),0)::int AS qin,
         COALESCE(-SUM(m.qty_delta) FILTER (WHERE m.qty_delta < 0),0)::int AS qout
    FROM ctx JOIN stock_movement m ON m.shop_id = ctx.shop_id AND m.occurred_at >= ctx.lo AND m.occurred_at < ctx.hi
   GROUP BY m.reason),
nm AS (   -- complete-sale lines with no 'sale' movement (backfilled sales). Movement rows carry the sale's occurred_at.
  SELECT COUNT(*) AS n
    FROM ctx CROSS JOIN ps JOIN sale_line l ON l.sale_id = ps.id
    LEFT JOIN (SELECT DISTINCT m.sale_id, m.product_id FROM stock_movement m
                WHERE m.shop_id = (SELECT shop_id FROM ctx) AND m.reason = 'sale'
                  AND m.occurred_at >= (SELECT lo FROM ctx) AND m.occurred_at < (SELECT hi FROM ctx)) mv
           ON mv.sale_id = l.sale_id AND mv.product_id = l.product_id
   WHERE mv.sale_id IS NULL),
li AS (SELECT l.product_id, l.qty, l.qty*l.unit_price AS rev FROM ps JOIN sale_line l ON l.sale_id = ps.id),
top_items AS (
  SELECT pr.name, SUM(li.qty)::int AS units, SUM(li.rev) AS revenue
    FROM li CROSS JOIN ctx JOIN product pr ON pr.id = li.product_id AND pr.shop_id = ctx.shop_id
   GROUP BY pr.id, pr.name ORDER BY units DESC, pr.name LIMIT 5),
top_cats AS (
  SELECT initcap(lower(btrim(pr.category))) AS category, SUM(li.qty)::int AS units, SUM(li.rev) AS revenue
    FROM li CROSS JOIN ctx JOIN product pr ON pr.id = li.product_id AND pr.shop_id = ctx.shop_id
   GROUP BY lower(btrim(pr.category)), initcap(lower(btrim(pr.category)))
   ORDER BY units DESC, 1 LIMIT 5),
att AS (   -- names only, never phone numbers; deactivated staff keep their history
  SELECT st2.name, st2.active, COUNT(*) AS n, SUM(ps.total) AS total
    FROM ps CROSS JOIN ctx JOIN staff st2 ON st2.id = ps.staff_id AND st2.shop_id = ctx.shop_id
   GROUP BY st2.id, st2.name, st2.active),
mv AS (SELECT m.product_id, SUM(m.qty_delta) AS on_hand,
              MIN(m.occurred_at) FILTER (WHERE m.qty_delta > 0 AND m.reason <> 'sale_void') AS first_in
         FROM ctx JOIN stock_movement m ON m.shop_id = ctx.shop_id AND m.occurred_at < ctx.hi
        GROUP BY m.product_id),
ls AS (SELECT l.product_id, MAX(s.occurred_at) AS last_sale
         FROM ctx JOIN sale s ON s.shop_id = ctx.shop_id AND s.status = 'complete' AND s.occurred_at < ctx.hi
         JOIN sale_line l ON l.sale_id = s.id GROUP BY l.product_id),
slow AS (
  SELECT pr.name, mv.on_hand::int AS on_hand, (ls.last_sale IS NULL) AS never_sold,
         (p_to - (COALESCE(ls.last_sale, mv.first_in) AT TIME ZONE ctx.tz)::date) AS days_quiet
    FROM ctx JOIN product pr ON pr.shop_id = ctx.shop_id AND pr.active
    JOIN mv ON mv.product_id = pr.id LEFT JOIN ls ON ls.product_id = pr.id
   WHERE mv.on_hand > 0
   ORDER BY days_quiet DESC NULLS LAST, pr.name LIMIT 10),
co AS (SELECT c.reason, COUNT(*) AS n, SUM(c.amount) AS amt
         FROM ctx JOIN cash_out c ON c.shop_id = ctx.shop_id AND c.occurred_at >= ctx.lo AND c.occurred_at < ctx.hi
        GROUP BY c.reason),
vd AS (SELECT COUNT(*) AS n, COALESCE(SUM(v.total),0) AS val
         FROM ctx JOIN sale s ON s.shop_id = ctx.shop_id AND s.status = 'void'
                              AND s.voided_at >= ctx.lo AND s.voided_at < ctx.hi
         LEFT JOIN LATERAL (SELECT SUM(l.qty*l.unit_price) - s.discount AS total FROM sale_line l WHERE l.sale_id = s.id) v ON true),
prev AS (SELECT fn_report_head(ctx.shop_id, ctx.plo, ctx.phi, p_prev_from, p_prev_to) AS h FROM ctx)
SELECT jsonb_build_object(
  'shop',   jsonb_build_object('name', ctx.name, 'has_logo', fn_shop_has_logo(ctx.shop_id)),  -- never the bytes
  'period', jsonb_build_object('from', to_char(p_from,'YYYY-MM-DD'), 'to', to_char(p_to,'YYYY-MM-DD'),
             'prev_from', to_char(p_prev_from,'YYYY-MM-DD'), 'prev_to', to_char(p_prev_to,'YYYY-MM-DD'),
             'timezone', ctx.tz),
  'sales',  jsonb_build_object('count', st.n, 'total', st.total, 'units', st.units,
              'discounts', st.disc, 'discount_count', st.disc_n),
  'daily',  COALESCE((SELECT jsonb_agg(jsonb_build_object('date', to_char(d.day,'YYYY-MM-DD'),
              'total', d.total, 'orders', d.n) ORDER BY d.day) FROM daily d), '[]'::jsonb),
  'money_in', jsonb_build_object('cash', m.cash, 'mpesa', m.mpesa, 'bank', m.bank, 'total', m.tot,
              'new_sales', m.n_tot, 'debts_collected', m.d_tot),
  'debt',   jsonb_build_object('owed_start', debt.owed_start, 'new_credit', debt.new_credit,
              'cleared', debt.cleared, 'voided', debt.voided, 'owed_end', debt.owed_end,
              'debtors_end', debt.debtors_end),
  'profit', jsonb_build_object('gross', st.gp, 'zero_cost_lines', st.zcl, 'zero_cost_revenue', st.zrev,
              'bills_accrued', bl.accrued, 'bills_accrued_count', bl.accrued_n,
              'bills_paid_in_period', bl.paid_in, 'bills_unpaid_now', bl.unpaid,
              'net_savings', st.gp - bl.accrued, 'bills_basis', 'bill_period_start_date'),
  'stock',  jsonb_build_object('opening', sm.opening, 'closing', sm.closing,
              'movements', COALESCE((SELECT jsonb_agg(jsonb_build_object('reason', r.reason, 'in', r.qin, 'out', r.qout)
                                                      ORDER BY r.reason) FROM smr r), '[]'::jsonb),
              'sale_lines_without_movement', nm.n),
  'top_items', COALESCE((SELECT jsonb_agg(jsonb_build_object('name', t.name, 'units', t.units, 'revenue', t.revenue)
                                          ORDER BY t.units DESC, t.name) FROM top_items t), '[]'::jsonb),
  'top_categories', COALESCE((SELECT jsonb_agg(jsonb_build_object('category', t.category, 'units', t.units,
                                          'revenue', t.revenue) ORDER BY t.units DESC, t.category) FROM top_cats t), '[]'::jsonb),
  'attendants', COALESCE((SELECT jsonb_agg(jsonb_build_object('name', a.name, 'active', a.active, 'sales', a.n,
                                          'total', a.total) ORDER BY a.total DESC, a.name) FROM att a), '[]'::jsonb),
  'slow_stock', COALESCE((SELECT jsonb_agg(jsonb_build_object('name', s.name, 'on_hand', s.on_hand,
                                          'never_sold', s.never_sold, 'days_quiet', s.days_quiet)
                                          ORDER BY s.days_quiet DESC NULLS LAST, s.name) FROM slow s), '[]'::jsonb),
  'cash_outs', jsonb_build_object('count', COALESCE((SELECT SUM(n) FROM co),0)::int,
              'total', COALESCE((SELECT SUM(amt) FROM co),0),
              'by_reason', COALESCE((SELECT jsonb_agg(jsonb_build_object('reason', c.reason, 'count', c.n, 'total', c.amt)
                                                      ORDER BY c.reason) FROM co c), '[]'::jsonb)),
  'voids',  jsonb_build_object('count', vd.n, 'value', vd.val),       -- information only, not subtracted
  'previous', prev.h,
  'change', jsonb_build_object(
    'sales_total',  fn_report_pct(st.total,     (prev.h->>'sales_total')::numeric),
    'orders',       fn_report_pct(st.n,         (prev.h->>'orders')::numeric),
    'units',        fn_report_pct(st.units,     (prev.h->>'units')::numeric),
    'gross_profit', fn_report_pct(st.gp,        (prev.h->>'gross_profit')::numeric),
    'money_in',     fn_report_pct(m.tot,        (prev.h->>'money_in')::numeric),
    'net_savings',  fn_report_pct(st.gp - bl.accrued, (prev.h->>'net_savings')::numeric))
)
FROM ctx CROSS JOIN st CROSS JOIN m CROSS JOIN debt CROSS JOIN bl CROSS JOIN sm CROSS JOIN nm
     CROSS JOIN vd CROSS JOIN prev;
$$;

-- ---------------------------------------------------------------- recording a sale
-- A longer argument list makes a NEW function, so the 8-argument one is dropped first (leaving both would
-- make every existing 8-argument call ambiguous), and its privileges are granted again.
DROP FUNCTION IF EXISTS sp_record_sale(uuid,uuid,jsonb,jsonb,text,text,timestamptz,text);
CREATE OR REPLACE FUNCTION sp_record_sale(
  p_client_uuid uuid,
  p_staff       uuid,
  p_lines       jsonb,
  p_payments    jsonb,
  p_customer    text    DEFAULT NULL,
  p_phone       text    DEFAULT NULL,
  p_occurred_at timestamptz DEFAULT now(),
  p_note        text    DEFAULT NULL,
  p_discount    numeric DEFAULT 0,        -- KES knocked off the whole sale (not a payment, not a debt)
  p_discount_reason text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_sale     uuid;
  v_shift    uuid;
  v_shop     uuid;
  v_line     jsonb;
  v_pay      jsonb;
  v_pid      uuid;
  v_qty      integer;
  v_onhand   integer;
  v_cost     numeric(10,2);
  v_name     text;
  v_total    numeric := 0;
  v_disc     numeric := round(COALESCE(p_discount, 0), 2);
  v_reason   text := NULLIF(btrim(COALESCE(p_discount_reason, '')), '');
BEGIN
  SELECT id INTO v_sale FROM sale WHERE client_uuid = p_client_uuid;
  IF FOUND THEN RETURN v_sale; END IF;

  IF jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'A sale needs at least one item' USING ERRCODE = '23514';
  END IF;

  IF v_disc < 0 THEN
    RAISE EXCEPTION 'A discount cannot be negative' USING ERRCODE = '23514';
  END IF;
  -- a queued offline sale must never be lost over a missing reason: keep it and flag it
  IF v_disc > 0 AND v_reason IS NULL THEN v_reason := 'No reason given'; END IF;
  IF v_disc = 0 THEN v_reason := NULL; END IF;

  SELECT shop_id INTO v_shop FROM staff WHERE id = p_staff;
  IF v_shop IS NULL THEN
    RAISE EXCEPTION 'Unknown staff member' USING ERRCODE = '23503';
  END IF;

  SELECT id INTO v_shift FROM shift WHERE staff_id = p_staff AND closed_at IS NULL;

  INSERT INTO sale (client_uuid, staff_id, shop_id, shift_id, customer_name, customer_phone,
                    occurred_at, note, discount, discount_reason)
  VALUES (p_client_uuid, p_staff, v_shop, v_shift, NULLIF(btrim(p_customer),''),
          NULLIF(btrim(p_phone),''), p_occurred_at, NULLIF(btrim(p_note),''), v_disc, v_reason)
  RETURNING id INTO v_sale;

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    v_pid := (v_line->>'product_id')::uuid;
    v_qty := (v_line->>'qty')::int;

    -- Lock the product row so two phones selling the last shacket at the same
    -- moment serialise instead of both succeeding. Scoped to this staff
    -- member's own shop: a sale can never reference another shop's product.
    SELECT name INTO v_name FROM product WHERE id = v_pid AND shop_id = v_shop FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Unknown product %', v_pid USING ERRCODE = '23503';
    END IF;

    v_onhand := fn_on_hand(v_pid);
    IF v_onhand < v_qty THEN
      RAISE EXCEPTION 'Only % of % left in stock, tried to sell %',
        v_onhand, v_name, v_qty USING ERRCODE = 'P0001';
    END IF;

    v_cost := fn_avg_cost(v_pid, p_occurred_at);

    INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
    VALUES (v_sale, v_pid, v_qty, (v_line->>'unit_price')::numeric, v_cost);
    v_total := v_total + v_qty * (v_line->>'unit_price')::numeric;

    INSERT INTO stock_movement (product_id, qty_delta, reason, sale_id, staff_id, shop_id, occurred_at)
    VALUES (v_pid, -v_qty, 'sale', v_sale, p_staff, v_shop, p_occurred_at);
  END LOOP;

  IF v_disc > v_total THEN
    RAISE EXCEPTION 'The discount cannot be more than the total of the sale' USING ERRCODE = '23514';
  END IF;

  FOR v_pay IN SELECT * FROM jsonb_array_elements(COALESCE(p_payments,'[]'::jsonb)) LOOP
    INSERT INTO payment (sale_id, client_uuid, method, amount, staff_id, shop_id, shift_id,
                         received_at, mpesa_ref)
    VALUES (v_sale, (v_pay->>'client_uuid')::uuid, (v_pay->>'method')::pay_method,
            (v_pay->>'amount')::numeric, p_staff, v_shop, v_shift, p_occurred_at,
            NULLIF(v_pay->>'mpesa_ref',''))
    ON CONFLICT (client_uuid) DO NOTHING;
  END LOOP;

  RETURN v_sale;
END;
$$;
REVOKE ALL ON FUNCTION sp_record_sale(uuid,uuid,jsonb,jsonb,text,text,timestamptz,text,numeric,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_record_sale(uuid,uuid,jsonb,jsonb,text,text,timestamptz,text,numeric,text) TO gt_owner, gt_attendant;

-- ---------------------------------------------------------------------------
-- Clearing an already-recorded debt as a discount.
--
-- A balance that turns out to have been a discount (the customer was let off
-- some of what they owed, rather than never having paid it) is not "credit
-- owed" any more. sp_waive_debt moves some or all of an existing sale's
-- balance into sale.discount -- never into payment, so cash-in and the till
-- count are untouched -- and records why in debt_waiver, which also makes the
-- call idempotent (a repeat with the same client_uuid is a no-op, the way a
-- retried payment or cash-out already behaves). Owner only: an attendant can
-- give a discount at the till (sp_record_sale) but cannot rewrite a debt
-- that is already on the books.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS debt_waiver (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_uuid uuid NOT NULL UNIQUE,
  sale_id uuid NOT NULL REFERENCES sale(id),
  shop_id uuid NOT NULL REFERENCES shop(id),
  amount numeric(10,2) NOT NULL CHECK (amount > 0),
  reason text NOT NULL,
  staff_id uuid NOT NULL REFERENCES staff(id),
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE debt_waiver ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_read_debt_waiver ON debt_waiver;
CREATE POLICY owner_read_debt_waiver ON debt_waiver FOR SELECT TO gt_owner USING (shop_id = current_shop());
REVOKE ALL ON debt_waiver FROM PUBLIC, gt_owner, gt_attendant;
GRANT SELECT ON debt_waiver TO gt_owner;

CREATE OR REPLACE FUNCTION sp_waive_debt(p_client_uuid uuid, p_sale uuid, p_actor uuid,
                                          p_amount numeric, p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid; v_role staff_role; v_discount numeric; v_lines numeric; v_paid numeric; v_balance numeric;
BEGIN
  IF current_staff() IS NOT NULL AND p_actor IS DISTINCT FROM current_staff() THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE='42501'; END IF;
  IF EXISTS (SELECT 1 FROM debt_waiver WHERE client_uuid = p_client_uuid) THEN RETURN; END IF;  -- already applied
  SELECT shop_id, role INTO v_shop, v_role FROM staff WHERE id = p_actor AND active;
  IF v_role IS DISTINCT FROM 'owner' THEN
    RAISE EXCEPTION 'Only the owner can clear a debt as a discount' USING ERRCODE='42501'; END IF;
  IF COALESCE(btrim(p_reason),'') = '' THEN
    RAISE EXCEPTION 'Say why this debt is being cleared as a discount' USING ERRCODE='23514'; END IF;
  SELECT s.discount INTO v_discount FROM sale s
   WHERE s.id = p_sale AND s.shop_id = v_shop AND s.status = 'complete' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'That sale is not open to a discount' USING ERRCODE='P0001'; END IF;
  SELECT COALESCE(SUM(qty*unit_price),0) INTO v_lines FROM sale_line WHERE sale_id = p_sale;
  SELECT COALESCE(SUM(amount),0) INTO v_paid FROM payment WHERE sale_id = p_sale;
  v_balance := v_lines - v_discount - v_paid;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Enter how much of the debt to clear as a discount' USING ERRCODE='23514'; END IF;
  IF round(p_amount,2) > round(v_balance,2) THEN
    RAISE EXCEPTION 'That is more than the KES % still owed on this sale', v_balance USING ERRCODE='23514'; END IF;

  INSERT INTO debt_waiver (client_uuid, sale_id, shop_id, amount, reason, staff_id)
  VALUES (p_client_uuid, p_sale, v_shop, round(p_amount,2), btrim(p_reason), p_actor);

  UPDATE sale SET discount = discount + round(p_amount,2),
                  discount_reason = CASE WHEN discount = 0 THEN btrim(p_reason)
                                          ELSE discount_reason || ' | ' || btrim(p_reason) END
   WHERE id = p_sale;
END $$;
REVOKE ALL ON FUNCTION sp_waive_debt(uuid,uuid,uuid,numeric,text) FROM PUBLIC, gt_attendant;
GRANT EXECUTE ON FUNCTION sp_waive_debt(uuid,uuid,uuid,numeric,text) TO gt_owner;
COMMIT;

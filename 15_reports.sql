-- ============================================================================
-- GentsThriftKe -- owner reports, release R1 (data only; no UI)
-- * composite indexes for range scans over years of history
-- * closes gt_attendant's table-wide SELECT on sale_line (it holds unit_cost)
-- * fn_report_core / fn_report_head: no role can call them; fn_report is the
--   only entry point (SECURITY DEFINER, owner only, day|week|month)
-- Safe to re-run. Do NOT re-run this after 16_shop_logo.sql unless
-- fn_shop_has_logo is guarded (it is: created only if missing).
-- ============================================================================
BEGIN;

CREATE INDEX IF NOT EXISTS sale_shop_occurred_idx      ON sale (shop_id, occurred_at);
CREATE INDEX IF NOT EXISTS payment_shop_received_idx   ON payment (shop_id, received_at);
CREATE INDEX IF NOT EXISTS stock_movement_shop_occ_idx ON stock_movement (shop_id, occurred_at);
CREATE INDEX IF NOT EXISTS sale_shop_voided_idx        ON sale (shop_id, voided_at) WHERE status = 'void';

-- latent leak: unit_cost readable by attendants (and no shop_id/RLS on sale_line)
REVOKE SELECT ON sale_line FROM gt_attendant;
-- OPTIONAL, needs owner OK (verified unused by any attendant path):
-- REVOKE INSERT ON sale_line FROM gt_attendant;

-- stub, replaced by 16_shop_logo.sql; created only if missing so re-runs are harmless
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'fn_shop_has_logo') THEN
    EXECUTE $f$CREATE FUNCTION fn_shop_has_logo(p_shop uuid) RETURNS boolean
      LANGUAGE sql STABLE SET search_path = public, pg_temp AS 'SELECT false' $f$;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION fn_report_pct(p_cur numeric, p_prev numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p_prev IS NULL OR p_prev = 0 THEN NULL
              ELSE round((p_cur - p_prev) / abs(p_prev) * 100, 1) END $$;

-- The same six headline numbers for any window (used for the previous period).
CREATE OR REPLACE FUNCTION fn_report_head(p_shop uuid, p_lo timestamptz, p_hi timestamptz,
                                          p_from date, p_to date)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
WITH ps AS (
  SELECT COALESCE(t.total,0) AS total, COALESCE(t.cost,0) AS cost, COALESCE(t.units,0) AS units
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

-- All figures for one shop. INVOKER, but only ever called from the DEFINER wrapper
-- (so it runs as the table owner and RLS does NOT apply): every read below carries
-- an explicit shop_id = p_shop. sale_line/payment lines are reached only through a
-- shop-filtered sale. Dates are inclusive local dates in the SHOP's timezone.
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
  SELECT s.id, s.staff_id, s.occurred_at,
         COALESCE(t.total,0) AS total, COALESCE(t.cost,0) AS cost, COALESCE(t.units,0) AS units,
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
              COALESCE(SUM(zrev),0) AS zrev FROM ps),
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
         COALESCE(t.total,0) AS total,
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
         LEFT JOIN LATERAL (SELECT SUM(l.qty*l.unit_price) AS total FROM sale_line l WHERE l.sale_id = s.id) v ON true),
prev AS (SELECT fn_report_head(ctx.shop_id, ctx.plo, ctx.phi, p_prev_from, p_prev_to) AS h FROM ctx)
SELECT jsonb_build_object(
  'shop',   jsonb_build_object('name', ctx.name, 'has_logo', fn_shop_has_logo(ctx.shop_id)),  -- never the bytes
  'period', jsonb_build_object('from', to_char(p_from,'YYYY-MM-DD'), 'to', to_char(p_to,'YYYY-MM-DD'),
             'prev_from', to_char(p_prev_from,'YYYY-MM-DD'), 'prev_to', to_char(p_prev_to,'YYYY-MM-DD'),
             'timezone', ctx.tz),
  'sales',  jsonb_build_object('count', st.n, 'total', st.total, 'units', st.units),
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

-- The gate. SECURITY DEFINER so that fn_report_core (which nobody can call) is reachable
-- ONLY through this function; the later paywall check goes here and cannot be bypassed.
CREATE OR REPLACE FUNCTION fn_report(p_granularity text, p_anchor date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := current_shop(); v_tz text; v_today date; v_anchor date;
        v_from date; v_to date; v_pfrom date; v_pfull date; v_pto date; v_el integer; v_len integer;
BEGIN
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM staff WHERE id = current_staff()
                                    AND shop_id = v_shop AND role = 'owner' AND active) THEN
    RETURN NULL;                                        -- attendants, no session, deactivated owners
  END IF;
  IF p_granularity IS NULL OR p_granularity NOT IN ('day','week','month') THEN
    RAISE EXCEPTION 'Only day, week and month reports are available' USING ERRCODE = '23514'; END IF;
  SELECT timezone INTO v_tz FROM shop WHERE id = v_shop;
  v_today  := (now() AT TIME ZONE v_tz)::date;
  v_anchor := COALESCE(p_anchor, v_today);
  IF v_anchor > v_today THEN RAISE EXCEPTION 'That date is in the future' USING ERRCODE = '23514'; END IF;
  IF p_granularity = 'day' THEN
    v_from := v_anchor; v_to := v_anchor; v_pfrom := v_anchor - 1; v_pfull := v_pfrom;
  ELSIF p_granularity = 'week' THEN                     -- ISO week, Monday first
    v_from := date_trunc('week', v_anchor::timestamp)::date; v_to := v_from + 6;
    v_pfrom := v_from - 7; v_pfull := v_from - 1;
  ELSE
    v_from := date_trunc('month', v_anchor::timestamp)::date;
    v_to := (v_from + interval '1 month' - interval '1 day')::date;
    v_pfrom := (v_from - interval '1 month')::date; v_pfull := v_from - 1;
  END IF;
  v_len := v_to - v_from + 1;
  v_el  := CASE WHEN v_today BETWEEN v_from AND v_to THEN v_today - v_from + 1 ELSE v_len END;
  v_pto := LEAST(v_pfrom + v_el - 1, v_pfull);          -- same number of elapsed days
  RETURN fn_report_core(v_shop, v_from, v_to, v_pfrom, v_pto)
         || jsonb_build_object('granularity', p_granularity, 'partial', v_el < v_len, 'elapsed_days', v_el);
END $$;

REVOKE ALL ON FUNCTION fn_report_pct(numeric,numeric), fn_shop_has_logo(uuid),
  fn_report_head(uuid,timestamptz,timestamptz,date,date),
  fn_report_core(uuid,date,date,date,date) FROM PUBLIC, gt_owner, gt_attendant, gt_app;
REVOKE ALL ON FUNCTION fn_report(text,date) FROM PUBLIC, gt_attendant, gt_app;
GRANT  EXECUTE ON FUNCTION fn_report(text,date) TO gt_owner;
COMMIT;

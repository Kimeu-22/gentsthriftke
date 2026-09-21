-- ============================================================================
-- GentsThriftKe — day count (the till) and variance, owner-only
--
-- * shop_day: one row per shop per day holding the counted cash. Owners can
--   read it; attendants have no access to the table.
-- * sp_record_day_count: the attendant (or owner) submits the counted cash. It
--   returns only {recorded:true}, so an attendant is never shown expected cash
--   or variance. Attendants: once per day, for today or yesterday. Owners can
--   correct a count (audited) up to 60 days back.
-- * fn_day_core(shop, date): the day figures (was fn_day_summary in 13_),
--   now taking the shop and using its own timezone, plus a "count" object
--   with the variance. Owner-only (EXECUTE granted to gt_owner alone); a shop
--   the caller cannot see gives NULL via row-level security.
-- * fn_day_summary(date): the owner wrapper the API calls, unchanged for callers.
-- Safe to re-run. Do NOT re-run 11_ or 13_ after this (they would put the older
-- fn_day_summary body back).
-- ============================================================================

BEGIN;
CREATE TABLE IF NOT EXISTS shop_day (
  shop_id uuid NOT NULL REFERENCES shop(id), day date NOT NULL,
  counted_cash numeric(10,2) CHECK (counted_cash >= 0),
  counted_by uuid REFERENCES staff(id), counted_at timestamptz, count_client_uuid uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (shop_id, day),
  CONSTRAINT shop_day_count_complete CHECK
    ((counted_cash IS NULL) = (counted_at IS NULL) AND (counted_cash IS NULL) = (counted_by IS NULL)));
ALTER TABLE shop_day ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_read_shop_day ON shop_day;
CREATE POLICY owner_read_shop_day ON shop_day FOR SELECT TO gt_owner USING (shop_id = current_shop());
REVOKE ALL ON shop_day FROM PUBLIC, gt_owner, gt_attendant;
GRANT SELECT ON shop_day TO gt_owner;            -- no attendant policy and no attendant grant

CREATE OR REPLACE FUNCTION sp_record_day_count(p_client_uuid uuid, p_counted numeric,
  p_at timestamptz DEFAULT now(), p_day date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_staff uuid := current_staff(); v_shop uuid; v_role staff_role; v_tz text;
        v_day date; v_today date; v_back integer; v_cur numeric; v_cur_uuid uuid;
BEGIN
  SELECT s.shop_id, s.role, sh.timezone INTO v_shop, v_role, v_tz
    FROM staff s JOIN shop sh ON sh.id = s.shop_id WHERE s.id = v_staff AND s.active;
  IF v_shop IS NULL THEN RAISE EXCEPTION 'No shop context for this session' USING ERRCODE='42501'; END IF;
  IF p_counted IS NULL OR p_counted < 0 OR p_counted > 99999999.99 THEN
    RAISE EXCEPTION 'Enter the cash you counted' USING ERRCODE='23514'; END IF;
  IF p_day IS NOT NULL AND v_role <> 'owner' THEN RAISE EXCEPTION 'Not allowed' USING ERRCODE='42501'; END IF;
  v_today := (now() AT TIME ZONE v_tz)::date;
  v_day := COALESCE(p_day, (LEAST(COALESCE(p_at, now()), now()) AT TIME ZONE v_tz)::date);
  -- how far back this person may count: attendants today or yesterday, owners 60 days.
  -- (Kept out of the IF: PL/pgSQL ends an IF condition at the first THEN, even inside a CASE.)
  v_back := CASE WHEN v_role = 'owner' THEN 60 ELSE 1 END;
  IF v_day > v_today OR v_day < v_today - v_back THEN
    RAISE EXCEPTION 'That day cannot be counted' USING ERRCODE='23514'; END IF;
  INSERT INTO shop_day (shop_id, day) VALUES (v_shop, v_day) ON CONFLICT (shop_id, day) DO NOTHING;
  SELECT counted_cash, count_client_uuid INTO v_cur, v_cur_uuid FROM shop_day
   WHERE shop_id=v_shop AND day=v_day FOR UPDATE;
  IF v_cur IS NULL THEN
    UPDATE shop_day SET counted_cash=round(p_counted,2), counted_by=v_staff, counted_at=now(),
           count_client_uuid=p_client_uuid WHERE shop_id=v_shop AND day=v_day;
  ELSIF v_cur_uuid = p_client_uuid THEN NULL;                        -- offline replay
  ELSIF v_role = 'owner' THEN                                        -- owners may correct, audited
    UPDATE shop_day SET counted_cash=round(p_counted,2), counted_by=v_staff, counted_at=now(),
           count_client_uuid=p_client_uuid WHERE shop_id=v_shop AND day=v_day;
    INSERT INTO audit_log (table_name,row_id,action,actor,before,after)
    VALUES ('shop_day', v_shop||':'||v_day, 'RECOUNT', v_staff,
            jsonb_build_object('counted_cash',v_cur), jsonb_build_object('counted_cash',round(p_counted,2)));
  ELSE RAISE EXCEPTION 'That day has already been counted' USING ERRCODE='P0001';
  END IF;
  RETURN jsonb_build_object('recorded', true);                       -- reveals nothing else
END $$;
REVOKE ALL ON FUNCTION sp_record_day_count(uuid,numeric,timestamptz,date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_record_day_count(uuid,numeric,timestamptz,date) TO gt_owner, gt_attendant;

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

-- fn_day_core is the only place the day figures are computed. Owner-only.
REVOKE ALL ON FUNCTION fn_day_core(uuid,date) FROM PUBLIC, gt_attendant;
GRANT  EXECUTE ON FUNCTION fn_day_core(uuid,date) TO gt_owner;

-- The API entry point: the caller's own shop, owners only (anyone else gets NULL).
CREATE OR REPLACE FUNCTION fn_day_summary(p_date date DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
  SELECT fn_day_core(current_shop(), p_date)
   WHERE EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND role = 'owner');
$$;
REVOKE ALL ON FUNCTION fn_day_summary(date) FROM PUBLIC, gt_attendant;
GRANT  EXECUTE ON FUNCTION fn_day_summary(date) TO gt_owner;

COMMIT;

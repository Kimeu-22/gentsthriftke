-- ============================================================================
-- GentsThriftKe — cash-out ledger, refunds on void, honest expected cash
--
-- * cash_out: append-only record of cash that left the till (bank drop, supplier,
--   bill, other, or a refund made when a sale is voided). Idempotent by
--   client_uuid so the offline queue can replay it. Owners can read it;
--   attendants have no access to the table and record only through
--   sp_record_cash_out (they can never read totals or history).
-- * sp_void_sale gains an optional refund: the refund becomes a cash_out on the
--   day the cash really left. The 06_ body is kept (row lock, shop check) and
--   the actor is now checked against the session.
-- * fn_day_summary: expected cash = float + cash in + cash received that day on
--   sales void now - cash out. Only cash.* changes; money_in.* and everything
--   else is exactly as in 11_shop_day.sql.
-- Safe to re-run. Do NOT re-run 11_shop_day.sql after this (it would put the
-- older fn_day_summary body back).
-- ============================================================================

BEGIN;
CREATE TABLE IF NOT EXISTS cash_out (
  id bigserial PRIMARY KEY, client_uuid uuid NOT NULL UNIQUE,
  shop_id uuid NOT NULL REFERENCES shop(id),
  amount numeric(10,2) NOT NULL CHECK (amount > 0),
  reason text NOT NULL CHECK (reason IN ('bank_drop','supplier','bill','refund','other')),
  note text, sale_id uuid REFERENCES sale(id),
  staff_id uuid NOT NULL REFERENCES staff(id), shift_id uuid REFERENCES shift(id),
  occurred_at timestamptz NOT NULL DEFAULT now(), created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT cash_out_refund_links_sale CHECK ((reason='refund') = (sale_id IS NOT NULL)),
  CONSTRAINT cash_out_other_needs_note CHECK (reason <> 'other' OR length(btrim(COALESCE(note,''))) > 0));
CREATE INDEX IF NOT EXISTS cash_out_shop_day_idx ON cash_out (shop_id, occurred_at);

CREATE OR REPLACE FUNCTION trg_ledger_immutable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'Cash-out records are never edited or deleted' USING ERRCODE='P0001'; END $$;
DROP TRIGGER IF EXISTS cash_out_immutable ON cash_out;
CREATE TRIGGER cash_out_immutable BEFORE UPDATE OR DELETE ON cash_out
  FOR EACH ROW EXECUTE FUNCTION trg_ledger_immutable();

ALTER TABLE cash_out ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_read_cash_out ON cash_out;
CREATE POLICY owner_read_cash_out ON cash_out FOR SELECT TO gt_owner USING (shop_id = current_shop());
REVOKE ALL ON cash_out FROM PUBLIC, gt_owner, gt_attendant;
GRANT SELECT ON cash_out TO gt_owner;        -- attendants: nothing on the table

-- Who records: owner AND attendant, via this function only. The attendant needs it because cash really
-- leaves the till on their watch; if they cannot log it, every variance is wrong. Least privilege: no
-- table access, cannot read history or totals, cannot use 'refund' (refunds only come from a void).
CREATE OR REPLACE FUNCTION sp_record_cash_out(p_client_uuid uuid, p_amount numeric, p_reason text,
  p_note text DEFAULT NULL, p_occurred_at timestamptz DEFAULT now())
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_staff uuid := current_staff(); v_shop uuid; v_id bigint; v_when timestamptz;
BEGIN
  SELECT shop_id INTO v_shop FROM staff WHERE id = v_staff AND active;
  IF v_shop IS NULL THEN RAISE EXCEPTION 'No shop context for this session' USING ERRCODE='42501'; END IF;
  SELECT id INTO v_id FROM cash_out WHERE client_uuid = p_client_uuid AND shop_id = v_shop;
  IF FOUND THEN RETURN v_id; END IF;                                   -- offline replay
  IF p_reason NOT IN ('bank_drop','supplier','bill','other') THEN
    RAISE EXCEPTION 'Pick bank drop, supplier, bill or other' USING ERRCODE='23514'; END IF;
  IF p_amount IS NULL OR p_amount <= 0 OR p_amount > 9999999.99 THEN
    RAISE EXCEPTION 'Enter the amount taken out' USING ERRCODE='23514'; END IF;
  IF p_reason='other' AND length(btrim(COALESCE(p_note,'')))=0 THEN
    RAISE EXCEPTION 'Say what "other" was for' USING ERRCODE='23514'; END IF;
  v_when := LEAST(COALESCE(p_occurred_at, now()), now());              -- a fast phone clock cannot post tomorrow
  IF v_when < now() - interval '48 hours' THEN
    RAISE EXCEPTION 'That cash-out is too old to record' USING ERRCODE='23514'; END IF;
  INSERT INTO cash_out (client_uuid,shop_id,amount,reason,note,staff_id,shift_id,occurred_at)
  VALUES (p_client_uuid, v_shop, round(p_amount,2), p_reason, NULLIF(btrim(p_note),''), v_staff,
          (SELECT id FROM shift WHERE staff_id=v_staff AND closed_at IS NULL), v_when) RETURNING id INTO v_id;
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION sp_record_cash_out(uuid,numeric,text,text,timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_record_cash_out(uuid,numeric,text,text,timestamptz) TO gt_owner, gt_attendant;

-- sp_void_sale: the 06_ body verbatim (FOR UPDATE race lock, shop check) plus an optional cash refund.
DROP FUNCTION IF EXISTS sp_void_sale(uuid,uuid,text);
CREATE OR REPLACE FUNCTION sp_void_sale(p_sale uuid, p_actor uuid, p_reason text, p_refund numeric DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE r record; v_shop uuid; v_cash numeric;
BEGIN
  IF current_staff() IS NOT NULL AND p_actor IS DISTINCT FROM current_staff() THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE='42501'; END IF;      -- hardening (finding 6)
  IF COALESCE(btrim(p_reason),'') = '' THEN RAISE EXCEPTION 'A void needs a reason' USING ERRCODE='23514'; END IF;
  SELECT shop_id INTO v_shop FROM staff WHERE id = p_actor;
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM sale WHERE id = p_sale AND shop_id = v_shop) THEN
    RAISE EXCEPTION 'That sale is not open to voiding' USING ERRCODE='P0001'; END IF;
  IF (SELECT status FROM sale WHERE id = p_sale FOR UPDATE) IS DISTINCT FROM 'complete' THEN
    RAISE EXCEPTION 'That sale is not open to voiding' USING ERRCODE='P0001'; END IF;
  FOR r IN SELECT product_id, qty FROM sale_line WHERE sale_id = p_sale LOOP
    INSERT INTO stock_movement (product_id,qty_delta,unit_cost,reason,sale_id,staff_id,shop_id,note)
    VALUES (r.product_id, r.qty, fn_avg_cost(r.product_id), 'sale_void', p_sale, p_actor, v_shop, 'Void: '||p_reason);
  END LOOP;
  UPDATE sale SET status='void', voided_by=p_actor, voided_at=now(), void_reason=p_reason WHERE id = p_sale;
  IF p_refund IS NOT NULL AND p_refund > 0 THEN
    SELECT COALESCE(SUM(amount),0) INTO v_cash FROM payment WHERE sale_id = p_sale AND method='cash';
    IF p_refund > v_cash THEN
      RAISE EXCEPTION 'The refund cannot be more than the cash paid on that sale (KES %)', v_cash USING ERRCODE='23514'; END IF;
    INSERT INTO cash_out (client_uuid,shop_id,amount,reason,note,sale_id,staff_id,shift_id,occurred_at)
    VALUES (gen_random_uuid(), v_shop, round(p_refund,2), 'refund', 'Void: '||p_reason, p_sale, p_actor,
            (SELECT id FROM shift WHERE staff_id=p_actor AND closed_at IS NULL), now());
  END IF;
END $$;
REVOKE EXECUTE ON FUNCTION sp_void_sale(uuid,uuid,text,numeric) FROM PUBLIC, gt_attendant;
GRANT  EXECUTE ON FUNCTION sp_void_sale(uuid,uuid,text,numeric) TO gt_owner;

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
    'opening_float',  fl.f,
    'cash_in',        m.n_cash + m.d_cash,
    'voided_cash_in', vc.amt,
    'cash_out',       co.total,
    'refunds',        co.refunds,
    'cash_out_count', co.n,
    'expected',       fl.f + m.n_cash + m.d_cash + vc.amt - co.total,
    'float_source',   'shop_default')
)
FROM ctx CROSS JOIN st CROSS JOIN ow CROSS JOIN un CROSS JOIN vd CROSS JOIN m CROSS JOIN fl CROSS JOIN vc CROSS JOIN co;
$$;

-- New functions default to EXECUTE for PUBLIC; take it away, owner only.
REVOKE ALL ON FUNCTION fn_day_summary(date) FROM PUBLIC, gt_attendant;
GRANT EXECUTE ON FUNCTION fn_day_summary(date) TO gt_owner;

-- New functions default to EXECUTE for PUBLIC; take it away, owner only.
REVOKE ALL ON FUNCTION fn_day_summary(date) FROM PUBLIC, gt_attendant;
GRANT EXECUTE ON FUNCTION fn_day_summary(date) TO gt_owner;

COMMIT;

-- ============================================================================
-- GentsThriftKe -- paid quarter / half-year / year reports.
--
-- Day, week and month reports stay free. A quarter, half-year or year report costs
-- KES 100 per period, paid once: the owner pays by M-Pesa to the app operator, sends
-- the M-Pesa code through sp_request_report, the operator checks it against their own
-- M-Pesa statement and approves it (operator-reports.mjs -> sp_decide_report_purchase).
-- From then on that period reopens for free.
--
-- The gate is inside fn_report (SECURITY DEFINER, so fn_report_core stays uncallable):
-- an unpaid period returns { locked: true, ... } with only the number of sales as a
-- teaser -- no money figures. Nobody but the operator's admin connection can change
-- report_purchase; the app roles have no privileges on it at all.
--
-- Replaces fn_report from 15_reports.sql: never re-run 15_ after this file.
-- Safe to re-run this file.
-- ============================================================================
BEGIN;

CREATE TABLE IF NOT EXISTS report_purchase (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id        uuid NOT NULL REFERENCES shop(id),
  granularity    text NOT NULL CHECK (granularity IN ('quarter','half','year')),
  period_start   date NOT NULL,
  amount         numeric(10,2) NOT NULL CHECK (amount >= 0),
  mpesa_code     text NOT NULL CHECK (mpesa_code ~ '^[A-Z0-9]{10}$'),
  status         text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected')),
  requested_by   uuid NOT NULL REFERENCES staff(id),
  requested_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  decided_at     timestamptz,
  decided_by     text,
  decision_note  text,
  CONSTRAINT report_purchase_decided CHECK ((status = 'pending') = (decided_at IS NULL)),
  CONSTRAINT report_purchase_period_start CHECK (
       (granularity = 'quarter' AND extract(month FROM period_start) IN (1,4,7,10) AND extract(day FROM period_start) = 1)
    OR (granularity = 'half'    AND extract(month FROM period_start) IN (1,7)      AND extract(day FROM period_start) = 1)
    OR (granularity = 'year'    AND extract(month FROM period_start) = 1           AND extract(day FROM period_start) = 1))
);
-- one live (waiting or approved) purchase per shop and period, and one live use of each M-Pesa code
CREATE UNIQUE INDEX IF NOT EXISTS report_purchase_live_period
  ON report_purchase (shop_id, granularity, period_start) WHERE status IN ('pending','approved');
CREATE UNIQUE INDEX IF NOT EXISTS report_purchase_live_code
  ON report_purchase (mpesa_code) WHERE status IN ('pending','approved');
CREATE INDEX IF NOT EXISTS report_purchase_pending_idx ON report_purchase (requested_at) WHERE status = 'pending';

ALTER TABLE report_purchase ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON report_purchase FROM PUBLIC, gt_owner, gt_attendant, gt_app;   -- reached only through the functions below

-- ---------------------------------------------------------------- helpers (not callable by the app roles)
CREATE OR REPLACE FUNCTION fn_report_price(p_granularity text) RETURNS numeric
LANGUAGE sql IMMUTABLE AS $$ SELECT CASE WHEN p_granularity IN ('quarter','half','year') THEN 100::numeric END $$;

-- first day of the calendar quarter / half-year / year that contains p_anchor
CREATE OR REPLACE FUNCTION fn_paid_period_start(p_granularity text, p_anchor date) RETURNS date
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p_granularity
    WHEN 'quarter' THEN date_trunc('quarter', p_anchor::timestamp)::date
    WHEN 'half'    THEN make_date(extract(year FROM p_anchor)::int, CASE WHEN extract(month FROM p_anchor) <= 6 THEN 1 ELSE 7 END, 1)
    WHEN 'year'    THEN date_trunc('year', p_anchor::timestamp)::date END $$;

-- ---------------------------------------------------------------- the gate (replaces the 15_ version)
CREATE OR REPLACE FUNCTION fn_report(p_granularity text, p_anchor date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := current_shop(); v_tz text; v_name text; v_today date; v_anchor date;
        v_from date; v_to date; v_pfrom date; v_pfull date; v_pto date; v_el integer; v_len integer;
        v_pur report_purchase%ROWTYPE; v_n bigint;
BEGIN
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM staff WHERE id = current_staff()
                                    AND shop_id = v_shop AND role = 'owner' AND active) THEN
    RETURN NULL;                                        -- attendants, no session, deactivated owners
  END IF;
  IF p_granularity IS NULL OR p_granularity NOT IN ('day','week','month','quarter','half','year') THEN
    RAISE EXCEPTION 'Pick day, week, month, quarter, half-year or year' USING ERRCODE = '23514'; END IF;
  SELECT timezone, name INTO v_tz, v_name FROM shop WHERE id = v_shop;
  v_today  := (now() AT TIME ZONE v_tz)::date;
  v_anchor := COALESCE(p_anchor, v_today);
  IF v_anchor > v_today THEN RAISE EXCEPTION 'That date is in the future' USING ERRCODE = '23514'; END IF;
  IF p_granularity = 'day' THEN
    v_from := v_anchor; v_to := v_anchor; v_pfrom := v_anchor - 1; v_pfull := v_pfrom;
  ELSIF p_granularity = 'week' THEN                     -- ISO week, Monday first
    v_from := date_trunc('week', v_anchor::timestamp)::date; v_to := v_from + 6;
    v_pfrom := v_from - 7; v_pfull := v_from - 1;
  ELSIF p_granularity = 'month' THEN
    v_from := date_trunc('month', v_anchor::timestamp)::date;
    v_to := (v_from + interval '1 month' - interval '1 day')::date;
    v_pfrom := (v_from - interval '1 month')::date; v_pfull := v_from - 1;
  ELSE                                                  -- calendar quarter, half-year or year
    v_from := fn_paid_period_start(p_granularity, v_anchor);
    v_to := (v_from + CASE p_granularity WHEN 'quarter' THEN interval '3 months' WHEN 'half' THEN interval '6 months'
                                         ELSE interval '1 year' END - interval '1 day')::date;
    v_pfrom := (v_from - CASE p_granularity WHEN 'quarter' THEN interval '3 months' WHEN 'half' THEN interval '6 months'
                                            ELSE interval '1 year' END)::date;
    v_pfull := v_from - 1;
  END IF;
  v_len := v_to - v_from + 1;
  v_el  := CASE WHEN v_today BETWEEN v_from AND v_to THEN v_today - v_from + 1 ELSE v_len END;
  v_pto := LEAST(v_pfrom + v_el - 1, v_pfull);          -- same number of elapsed days

  IF p_granularity IN ('quarter','half','year')
     AND NOT EXISTS (SELECT 1 FROM report_purchase WHERE shop_id = v_shop AND granularity = p_granularity
                        AND period_start = v_from AND status = 'approved') THEN
    SELECT * INTO v_pur FROM report_purchase
     WHERE shop_id = v_shop AND granularity = p_granularity AND period_start = v_from
     ORDER BY requested_at DESC LIMIT 1;
    SELECT count(*) INTO v_n FROM sale s
     WHERE s.shop_id = v_shop AND s.status = 'complete'
       AND s.occurred_at >= (v_from::timestamp AT TIME ZONE v_tz)
       AND s.occurred_at <  ((v_to + 1)::timestamp AT TIME ZONE v_tz);
    RETURN jsonb_build_object(                          -- a teaser with no money in it
      'locked', true, 'granularity', p_granularity, 'partial', v_el < v_len, 'elapsed_days', v_el,
      'shop', jsonb_build_object('name', v_name),
      'period', jsonb_build_object('from', to_char(v_from,'YYYY-MM-DD'), 'to', to_char(v_to,'YYYY-MM-DD'), 'timezone', v_tz),
      'price', fn_report_price(p_granularity), 'sales_count', v_n,
      'purchase', CASE WHEN v_pur.id IS NULL THEN NULL ELSE jsonb_build_object(
                    'id', v_pur.id, 'status', v_pur.status, 'mpesa_code', v_pur.mpesa_code,
                    'requested_at', v_pur.requested_at, 'note', v_pur.decision_note) END);
  END IF;

  RETURN fn_report_core(v_shop, v_from, v_to, v_pfrom, v_pto)
         || jsonb_build_object('granularity', p_granularity, 'partial', v_el < v_len, 'elapsed_days', v_el);
END $$;

-- ---------------------------------------------------------------- owner: ask for a paid report to be unlocked
CREATE OR REPLACE FUNCTION sp_request_report(p_granularity text, p_anchor date, p_mpesa_code text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := current_shop(); v_tz text; v_today date; v_start date; v_code text; v_row report_purchase%ROWTYPE;
BEGIN
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND shop_id = v_shop
                                    AND role = 'owner' AND active) THEN
    RAISE EXCEPTION 'Only the owner can unlock reports' USING ERRCODE = '42501'; END IF;
  IF p_granularity IS NULL OR p_granularity NOT IN ('quarter','half','year') THEN
    RAISE EXCEPTION 'Only quarter, half-year and year reports are paid for' USING ERRCODE = '23514'; END IF;
  v_code := upper(btrim(COALESCE(p_mpesa_code, '')));
  IF v_code !~ '^[A-Z0-9]{10}$' THEN
    RAISE EXCEPTION 'Enter the 10-character M-Pesa code from your payment message' USING ERRCODE = '23514'; END IF;
  SELECT timezone INTO v_tz FROM shop WHERE id = v_shop;
  v_today := (now() AT TIME ZONE v_tz)::date;
  IF COALESCE(p_anchor, v_today) > v_today THEN
    RAISE EXCEPTION 'That date is in the future' USING ERRCODE = '23514'; END IF;
  v_start := fn_paid_period_start(p_granularity, COALESCE(p_anchor, v_today));

  IF EXISTS (SELECT 1 FROM report_purchase WHERE shop_id = v_shop AND granularity = p_granularity
                AND period_start = v_start AND status = 'approved') THEN
    RAISE EXCEPTION 'That report is already unlocked'; END IF;
  IF EXISTS (SELECT 1 FROM report_purchase WHERE shop_id = v_shop AND granularity = p_granularity
                AND period_start = v_start AND status = 'pending') THEN
    RAISE EXCEPTION 'A payment for this report is already waiting for approval'; END IF;
  IF (SELECT count(*) FROM report_purchase WHERE shop_id = v_shop AND status = 'pending') >= 10 THEN
    RAISE EXCEPTION 'Too many payments are waiting for approval. Wait for them to be approved first'; END IF;
  IF EXISTS (SELECT 1 FROM report_purchase WHERE mpesa_code = v_code AND status IN ('pending','approved')) THEN
    RAISE EXCEPTION 'That M-Pesa code has already been used'; END IF;

  INSERT INTO report_purchase (shop_id, granularity, period_start, amount, mpesa_code, requested_by)
  VALUES (v_shop, p_granularity, v_start, fn_report_price(p_granularity), v_code, current_staff())
  RETURNING * INTO v_row;
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after)
  VALUES ('report_purchase', v_row.id::text, 'REPORT_REQUESTED', current_staff(), NULL,
          jsonb_build_object('granularity', v_row.granularity, 'period_start', v_row.period_start,
                             'amount', v_row.amount, 'mpesa_code', v_row.mpesa_code));
  RETURN jsonb_build_object('id', v_row.id, 'status', v_row.status, 'granularity', v_row.granularity,
                            'period_start', to_char(v_row.period_start,'YYYY-MM-DD'), 'amount', v_row.amount,
                            'mpesa_code', v_row.mpesa_code);
END $$;

-- ---------------------------------------------------------------- operator: approve or reject (admin connection only)
CREATE OR REPLACE FUNCTION sp_decide_report_purchase(p_id uuid, p_approve boolean, p_note text, p_operator text)
RETURNS jsonb LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE v_row report_purchase%ROWTYPE;
BEGIN
  SELECT * INTO v_row FROM report_purchase WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'No such report payment'; END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'That payment was already %', v_row.status; END IF;
  IF p_approve IS NULL THEN RAISE EXCEPTION 'Say whether to approve or reject'; END IF;
  IF NOT p_approve AND btrim(COALESCE(p_note, '')) = '' THEN RAISE EXCEPTION 'Say why it is being rejected'; END IF;
  UPDATE report_purchase
     SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
         decided_at = now(), decided_by = NULLIF(btrim(COALESCE(p_operator, '')), ''), decision_note = NULLIF(btrim(COALESCE(p_note, '')), '')
   WHERE id = p_id RETURNING * INTO v_row;
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after)
  VALUES ('report_purchase', v_row.id::text, CASE WHEN p_approve THEN 'REPORT_APPROVED' ELSE 'REPORT_REJECTED' END, NULL,
          jsonb_build_object('status', 'pending'),
          jsonb_build_object('status', v_row.status, 'operator', v_row.decided_by, 'note', v_row.decision_note));
  RETURN jsonb_build_object('id', v_row.id, 'status', v_row.status);
END $$;

REVOKE ALL ON FUNCTION fn_report_price(text), fn_paid_period_start(text,date),
  sp_decide_report_purchase(uuid,boolean,text,text) FROM PUBLIC, gt_owner, gt_attendant, gt_app;
REVOKE ALL ON FUNCTION fn_report(text,date), sp_request_report(text,date,text) FROM PUBLIC, gt_attendant, gt_app;
GRANT  EXECUTE ON FUNCTION fn_report(text,date), sp_request_report(text,date,text) TO gt_owner;
COMMIT;

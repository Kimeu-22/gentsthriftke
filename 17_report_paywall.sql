-- ============================================================================
-- GentsThriftKe -- paid quarter / half-year / year reports: a KES 100 DAY PASS.
--
-- Day, week and month reports stay free. One KES 100 payment opens EVERY quarter,
-- half-year and year report (any period, any year) until midnight, shop time, on the
-- day the operator approves it. The next day they lock again and need a new payment.
--
-- Flow: the owner pays the app operator by M-Pesa and sends the M-Pesa code through
-- sp_request_report; the operator checks it against their own M-Pesa statement and
-- approves it (operator-reports.mjs -> sp_decide_report_purchase), which stamps
-- valid_on with the shop's local date of that moment.
--
-- The gate is inside fn_report (SECURITY DEFINER, so fn_report_core stays uncallable):
-- without a pass valid today, a quarter/half-year/year returns { locked: true, ... }
-- with only the number of sales as a teaser -- no money figures. Nobody but the
-- operator's admin connection can change report_purchase; the app roles have no
-- privileges on it at all.
--
-- Replaces fn_report from 15_reports.sql: never re-run 15_ after this file.
-- Safe to re-run this file.
-- ============================================================================
BEGIN;

CREATE TABLE IF NOT EXISTS report_purchase (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id        uuid NOT NULL REFERENCES shop(id),
  amount         numeric(10,2) NOT NULL CHECK (amount >= 0),
  mpesa_code     text NOT NULL CHECK (mpesa_code ~ '^[A-Z0-9]{10}$'),
  status         text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected')),
  requested_by   uuid NOT NULL REFERENCES staff(id),
  requested_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  decided_at     timestamptz,
  decided_by     text,
  decision_note  text,
  valid_on       date,                                 -- the one day (shop time) this payment opens paid reports
  CONSTRAINT report_purchase_decided CHECK ((status = 'pending') = (decided_at IS NULL)),
  CONSTRAINT report_purchase_valid_on CHECK ((status = 'approved') = (valid_on IS NOT NULL))
);
-- one payment waiting per shop, one pass per shop per day, and one live use of each M-Pesa code
CREATE UNIQUE INDEX IF NOT EXISTS report_purchase_one_pending
  ON report_purchase (shop_id) WHERE status = 'pending';
CREATE UNIQUE INDEX IF NOT EXISTS report_purchase_one_pass_a_day
  ON report_purchase (shop_id, valid_on) WHERE status = 'approved';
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
        v_pur report_purchase%ROWTYPE; v_n bigint; v_paid boolean;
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

  IF p_granularity IN ('quarter','half','year') THEN
    v_paid := EXISTS (SELECT 1 FROM report_purchase WHERE shop_id = v_shop AND status = 'approved' AND valid_on = v_today);
    IF NOT v_paid THEN
      SELECT * INTO v_pur FROM report_purchase WHERE shop_id = v_shop ORDER BY requested_at DESC LIMIT 1;
      SELECT count(*) INTO v_n FROM sale s
       WHERE s.shop_id = v_shop AND s.status = 'complete'
         AND s.occurred_at >= (v_from::timestamp AT TIME ZONE v_tz)
         AND s.occurred_at <  ((v_to + 1)::timestamp AT TIME ZONE v_tz);
      RETURN jsonb_build_object(                        -- a teaser with no money in it
        'locked', true, 'granularity', p_granularity, 'partial', v_el < v_len, 'elapsed_days', v_el,
        'shop', jsonb_build_object('name', v_name),
        'period', jsonb_build_object('from', to_char(v_from,'YYYY-MM-DD'), 'to', to_char(v_to,'YYYY-MM-DD'), 'timezone', v_tz),
        'price', fn_report_price(p_granularity), 'sales_count', v_n,
        -- the latest payment: waiting, rejected (with the operator's note), or an earlier day's pass that has ended
        'purchase', CASE WHEN v_pur.id IS NULL THEN NULL ELSE jsonb_build_object(
                      'id', v_pur.id, 'status', CASE WHEN v_pur.status = 'approved' THEN 'expired' ELSE v_pur.status END,
                      'mpesa_code', v_pur.mpesa_code, 'requested_at', v_pur.requested_at, 'note', v_pur.decision_note,
                      'valid_on', to_char(v_pur.valid_on, 'YYYY-MM-DD')) END);
    END IF;
    RETURN fn_report_core(v_shop, v_from, v_to, v_pfrom, v_pto)
           || jsonb_build_object('granularity', p_granularity, 'partial', v_el < v_len, 'elapsed_days', v_el,
                                 'pass_valid_on', to_char(v_today, 'YYYY-MM-DD'));
  END IF;

  RETURN fn_report_core(v_shop, v_from, v_to, v_pfrom, v_pto)
         || jsonb_build_object('granularity', p_granularity, 'partial', v_el < v_len, 'elapsed_days', v_el);
END $$;

-- ---------------------------------------------------------------- owner: send the M-Pesa code for a day pass
CREATE OR REPLACE FUNCTION sp_request_report(p_mpesa_code text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := current_shop(); v_tz text; v_today date; v_code text; v_row report_purchase%ROWTYPE;
BEGIN
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND shop_id = v_shop
                                    AND role = 'owner' AND active) THEN
    RAISE EXCEPTION 'Only the owner can unlock reports' USING ERRCODE = '42501'; END IF;
  v_code := upper(btrim(COALESCE(p_mpesa_code, '')));
  IF v_code !~ '^[A-Z0-9]{10}$' THEN
    RAISE EXCEPTION 'Enter the 10-character M-Pesa code from your payment message' USING ERRCODE = '23514'; END IF;
  SELECT timezone INTO v_tz FROM shop WHERE id = v_shop;
  v_today := (now() AT TIME ZONE v_tz)::date;

  IF EXISTS (SELECT 1 FROM report_purchase WHERE shop_id = v_shop AND status = 'approved' AND valid_on = v_today) THEN
    RAISE EXCEPTION 'Paid reports are already open for you today'; END IF;
  IF EXISTS (SELECT 1 FROM report_purchase WHERE shop_id = v_shop AND status = 'pending') THEN
    RAISE EXCEPTION 'A payment is already waiting for approval'; END IF;
  IF EXISTS (SELECT 1 FROM report_purchase WHERE mpesa_code = v_code AND status IN ('pending','approved')) THEN
    RAISE EXCEPTION 'That M-Pesa code has already been used'; END IF;

  INSERT INTO report_purchase (shop_id, amount, mpesa_code, requested_by)
  VALUES (v_shop, fn_report_price('quarter'), v_code, current_staff())
  RETURNING * INTO v_row;
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after)
  VALUES ('report_purchase', v_row.id::text, 'REPORT_REQUESTED', current_staff(), NULL,
          jsonb_build_object('amount', v_row.amount, 'mpesa_code', v_row.mpesa_code));
  RETURN jsonb_build_object('id', v_row.id, 'status', v_row.status, 'amount', v_row.amount,
                            'mpesa_code', v_row.mpesa_code);
END $$;

-- ---------------------------------------------------------------- operator: approve or reject (admin connection only)
-- Approving opens paid reports until midnight, SHOP time, of the day it is approved.
CREATE OR REPLACE FUNCTION sp_decide_report_purchase(p_id uuid, p_approve boolean, p_note text, p_operator text)
RETURNS jsonb LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE v_row report_purchase%ROWTYPE; v_tz text; v_today date;
BEGIN
  SELECT * INTO v_row FROM report_purchase WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'No such report payment'; END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'That payment was already %', v_row.status; END IF;
  IF p_approve IS NULL THEN RAISE EXCEPTION 'Say whether to approve or reject'; END IF;
  IF NOT p_approve AND btrim(COALESCE(p_note, '')) = '' THEN RAISE EXCEPTION 'Say why it is being rejected'; END IF;
  SELECT timezone INTO v_tz FROM shop WHERE id = v_row.shop_id;
  v_today := (now() AT TIME ZONE v_tz)::date;
  UPDATE report_purchase
     SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
         valid_on = CASE WHEN p_approve THEN v_today END,
         decided_at = now(), decided_by = NULLIF(btrim(COALESCE(p_operator, '')), ''), decision_note = NULLIF(btrim(COALESCE(p_note, '')), '')
   WHERE id = p_id RETURNING * INTO v_row;
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after)
  VALUES ('report_purchase', v_row.id::text, CASE WHEN p_approve THEN 'REPORT_APPROVED' ELSE 'REPORT_REJECTED' END, NULL,
          jsonb_build_object('status', 'pending'),
          jsonb_build_object('status', v_row.status, 'operator', v_row.decided_by, 'note', v_row.decision_note,
                             'valid_on', v_row.valid_on));
  RETURN jsonb_build_object('id', v_row.id, 'status', v_row.status, 'valid_on', to_char(v_row.valid_on, 'YYYY-MM-DD'));
END $$;

REVOKE ALL ON FUNCTION fn_report_price(text), fn_paid_period_start(text,date),
  sp_decide_report_purchase(uuid,boolean,text,text) FROM PUBLIC, gt_owner, gt_attendant, gt_app;
REVOKE ALL ON FUNCTION fn_report(text,date), sp_request_report(text) FROM PUBLIC, gt_attendant, gt_app;
GRANT  EXECUTE ON FUNCTION fn_report(text,date), sp_request_report(text) TO gt_owner;
COMMIT;

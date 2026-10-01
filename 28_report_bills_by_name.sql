-- ============================================================================
-- GentsThriftKe — itemised bills in the owner report ("bills by name")
--
-- Decisions (Kimsy, 2026-10-01):
--   * The report lists the period's bills grouped by name: how many, how much,
--     how much is still unpaid. This is where stopped recurring bills live on,
--     since the Money screen only shows templates that still repeat.
--   * Same rule as the "Bills for this period" figure (bill.period inside the
--     report dates), so the rows always add up to profit.bills_accrued.
--   * A recurring bill is grouped under its template's CURRENT name (a renamed
--     WiFi stays one row); a one-off bill with the same name joins that row.
--   * Locked (unpaid quarter / half-year / year) reports carry no bill rows.
--
-- fn_report_bills is not callable by any app role, like fn_report_core: it is
-- reached only through fn_report, which is SECURITY DEFINER, so it bypasses RLS
-- and filters on its p_shop argument explicitly.
--
-- fn_report below is an EXACT copy of the 17_report_paywall.sql version (the
-- paywall gate is untouched); only its two "report is open" RETURN lines add
-- 'bills_by_name'. Never re-run 17_ after this file.
-- Safe to re-run this file.
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_report_bills(p_shop uuid, p_from date, p_to date)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
SELECT COALESCE(jsonb_agg(jsonb_build_object(
         'name', g.name, 'repeats', g.repeats, 'count', g.n, 'amount', g.amount,
         'unpaid', g.unpaid, 'unpaid_estimated', g.unpaid_est)
       ORDER BY g.amount DESC, lower(g.name)), '[]'::jsonb)
  FROM (SELECT (array_agg(COALESCE(t.name, b.name) ORDER BY (t.id IS NULL), b.period DESC))[1] AS name,
               bool_or(b.template_id IS NOT NULL)                              AS repeats,
               count(*)                                                        AS n,
               SUM(b.amount)                                                   AS amount,
               COALESCE(SUM(b.amount) FILTER (WHERE b.paid_at IS NULL), 0)     AS unpaid,
               COALESCE(bool_or(b.paid_at IS NULL AND b.amount_estimated), false) AS unpaid_est
          FROM bill b
          LEFT JOIN bill_template t ON t.id = b.template_id AND t.shop_id = b.shop_id
         WHERE b.shop_id = p_shop AND b.period >= p_from AND b.period <= p_to
         GROUP BY lower(btrim(COALESCE(t.name, b.name)))) g;
$$;
REVOKE ALL ON FUNCTION fn_report_bills(uuid, date, date) FROM PUBLIC, gt_owner, gt_attendant, gt_app;

-- ---------------------------------------------------------------- the gate (copy of 17_, plus bills_by_name)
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
                                 'pass_valid_on', to_char(v_today, 'YYYY-MM-DD'),
                                 'bills_by_name', fn_report_bills(v_shop, v_from, v_to));
  END IF;

  RETURN fn_report_core(v_shop, v_from, v_to, v_pfrom, v_pto)
         || jsonb_build_object('granularity', p_granularity, 'partial', v_el < v_len, 'elapsed_days', v_el,
                               'bills_by_name', fn_report_bills(v_shop, v_from, v_to));
END $$;
REVOKE ALL ON FUNCTION fn_report(text,date) FROM PUBLIC, gt_attendant, gt_app;
GRANT  EXECUTE ON FUNCTION fn_report(text,date) TO gt_owner;

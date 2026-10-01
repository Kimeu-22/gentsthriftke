-- ============================================================================
-- GentsThriftKe — recurring bills (rent, WiFi, electricity, licences ...)
--
-- Decisions (Kimsy, 2026-09-30):
--   * A recurring bill is a TEMPLATE that stamps out ordinary `bill` rows, one
--     per period. Reports, v_month_pnl and the dashboard keep reading `bill`
--     by `period`, so none of them change.
--   * Frequency is every N months (1 = monthly; 3, 6, 12 for licences and
--     insurance).
--   * An amount that changes each time (WiFi, KPLC) is generated as an
--     ESTIMATE (bill.amount_estimated); the owner confirms the real amount
--     when paying, and the bill is updated to it.
--   * Editing a template updates its future bills and its still-unpaid bills
--     from the current period on. Paid bills never change. Frequency and
--     start month cannot be edited: stop the bill and make a new one.
--   * "Stop" sets an end period; nothing is generated after it. Bills already
--     created stay until paid. There is no delete or cancel of bills.
--   * Paying a bill never touches the till.
--
-- Generation is lazy and idempotent: there is no scheduler in this app, so the
-- bills are created whenever the owner opens the dashboard (and when a
-- template is created or stopped). Two unique indexes make a repeat harmless:
-- (template_id, period) and the existing (shop_id, period, lower(name)), so a
-- one-off bill the owner already typed in for the month is never doubled.
--
-- "This month" is the shop's own month (shop.timezone), like the reports.
--
-- Every function below is SECURITY DEFINER (bill_template is written only
-- through them, as writeoff_request is) and carries an explicit owner check
-- and shop_id = that owner's shop: RLS does not protect definer functions.
-- ============================================================================

CREATE TABLE IF NOT EXISTS bill_template (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id        uuid NOT NULL REFERENCES shop(id),
  name           text NOT NULL CHECK (name = btrim(name) AND length(name) > 0),
  amount         numeric(10,2) NOT NULL DEFAULT 0 CHECK (amount >= 0),
  amount_varies  boolean NOT NULL DEFAULT false,
  due_day        smallint NOT NULL CHECK (due_day BETWEEN 1 AND 31),
  every_n_months smallint NOT NULL DEFAULT 1 CHECK (every_n_months BETWEEN 1 AND 12),
  start_period   date NOT NULL,                 -- always the 1st of a month
  end_period     date,                          -- last period to charge; NULL = keeps going
  created_by     uuid REFERENCES staff(id),
  created_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT bill_template_start_is_month_start CHECK (start_period = date_trunc('month', start_period)::date),
  CONSTRAINT bill_template_end_is_month_start   CHECK (end_period IS NULL OR
    (end_period = date_trunc('month', end_period)::date AND end_period >= start_period))
);
CREATE INDEX IF NOT EXISTS bill_template_shop_id_idx ON bill_template (shop_id);
-- Two live templates with the same name would fight over the same (period, name) slot.
CREATE UNIQUE INDEX IF NOT EXISTS bill_template_live_name
  ON bill_template (shop_id, lower(name)) WHERE end_period IS NULL;

ALTER TABLE bill ADD COLUMN IF NOT EXISTS template_id uuid REFERENCES bill_template(id);
ALTER TABLE bill ADD COLUMN IF NOT EXISTS amount_estimated boolean NOT NULL DEFAULT false;
CREATE UNIQUE INDEX IF NOT EXISTS bill_template_period_once
  ON bill (template_id, period) WHERE template_id IS NOT NULL;

ALTER TABLE bill_template ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_read_bill_template ON bill_template;
CREATE POLICY owner_read_bill_template ON bill_template FOR SELECT TO gt_owner
  USING (shop_id = current_shop());
REVOKE ALL ON bill_template FROM PUBLIC, gt_owner, gt_attendant;
GRANT SELECT ON bill_template TO gt_owner;      -- writes go through the functions below only

DROP TRIGGER IF EXISTS audit_bill_template ON bill_template;
CREATE TRIGGER audit_bill_template AFTER INSERT OR UPDATE ON bill_template
  FOR EACH ROW EXECUTE FUNCTION trg_audit();

-- ---------------------------------------------------------------- helpers

-- Due date inside a period: the due day, clamped to the month's last day (31 -> 28 in February).
CREATE OR REPLACE FUNCTION fn_bill_due_date(p_period date, p_due_day integer) RETURNS date
LANGUAGE sql IMMUTABLE AS $$
  -- timestamp (not timestamptz) keeps this independent of the session timezone, so IMMUTABLE is true.
  SELECT p_period + (LEAST(p_due_day,
           EXTRACT(day FROM (date_trunc('month', p_period::timestamp) + interval '1 month - 1 day'))::int) - 1);
$$;

-- The caller's shop, only if the caller is an active owner. Internal: not granted to anyone.
CREATE OR REPLACE FUNCTION fn_bill_owner_shop() RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid;
BEGIN
  SELECT shop_id INTO v_shop FROM staff WHERE id = current_staff() AND active AND role = 'owner';
  IF v_shop IS NULL THEN
    RAISE EXCEPTION 'Only the owner can manage recurring bills' USING ERRCODE = '42501';
  END IF;
  RETURN v_shop;
END $$;
REVOKE ALL ON FUNCTION fn_bill_owner_shop() FROM PUBLIC;

-- First day of the shop's current month, in the shop's own timezone. Internal.
CREATE OR REPLACE FUNCTION fn_shop_current_month(p_shop uuid) RETURNS date
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT date_trunc('month', now() AT TIME ZONE sh.timezone)::date FROM shop sh WHERE sh.id = p_shop;
$$;
REVOKE ALL ON FUNCTION fn_shop_current_month(uuid) FROM PUBLIC;

-- ---------------------------------------------------------------- generation

-- Creates every missing bill for one shop up to period p_cur. Never changes a bill
-- that already exists, so paid and confirmed bills stay as they are. Internal; the
-- explicit p_cur is what lets the SQL test pin "today".
CREATE OR REPLACE FUNCTION fn_generate_bills_for_shop(p_shop uuid, p_cur date) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_n integer;
BEGIN
  INSERT INTO bill (shop_id, period, name, amount, due_date, template_id, amount_estimated)
  SELECT t.shop_id,
         (t.start_period + (k * interval '1 month'))::date,
         t.name, t.amount,
         fn_bill_due_date((t.start_period + (k * interval '1 month'))::date, t.due_day),
         t.id, t.amount_varies
    FROM bill_template t
   CROSS JOIN LATERAL generate_series(0,
           ((EXTRACT(year  FROM LEAST(p_cur, COALESCE(t.end_period, p_cur))) - EXTRACT(year  FROM t.start_period)) * 12
          +  EXTRACT(month FROM LEAST(p_cur, COALESCE(t.end_period, p_cur))) - EXTRACT(month FROM t.start_period))::int,
           t.every_n_months) k
   WHERE t.shop_id = p_shop
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;
REVOKE ALL ON FUNCTION fn_generate_bills_for_shop(uuid, date) FROM PUBLIC;

-- Owner-facing: bring this owner's shop up to date. Called when the dashboard opens.
CREATE OR REPLACE FUNCTION sp_generate_recurring_bills() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := fn_bill_owner_shop();
BEGIN
  RETURN fn_generate_bills_for_shop(v_shop, fn_shop_current_month(v_shop));
END $$;
REVOKE ALL ON FUNCTION sp_generate_recurring_bills() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_generate_recurring_bills() TO gt_owner;

-- ---------------------------------------------------------------- create / edit / stop

CREATE OR REPLACE FUNCTION sp_create_bill_template(p_name text, p_amount numeric, p_varies boolean,
    p_due_day integer, p_every_n integer DEFAULT 1, p_start date DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := fn_bill_owner_shop(); v_cur date; v_start date; v_name text; v_id uuid;
BEGIN
  v_name := btrim(COALESCE(p_name, ''));
  IF v_name = '' THEN RAISE EXCEPTION 'Enter a bill name' USING ERRCODE = '23514'; END IF;
  IF p_amount IS NULL OR p_amount < 0 THEN RAISE EXCEPTION 'Enter a valid amount' USING ERRCODE = '23514'; END IF;
  IF p_due_day IS NULL OR p_due_day < 1 OR p_due_day > 31 THEN
    RAISE EXCEPTION 'Pick a due day between 1 and 31' USING ERRCODE = '23514'; END IF;
  IF p_every_n IS NULL OR p_every_n < 1 OR p_every_n > 12 THEN
    RAISE EXCEPTION 'Repeat every 1 to 12 months' USING ERRCODE = '23514'; END IF;

  v_cur   := fn_shop_current_month(v_shop);
  v_start := COALESCE(date_trunc('month', p_start)::date, v_cur);
  IF v_start < v_cur THEN
    RAISE EXCEPTION 'A recurring bill can only start this month or later' USING ERRCODE = '23514'; END IF;

  INSERT INTO bill_template (shop_id, name, amount, amount_varies, due_day, every_n_months, start_period, created_by)
  VALUES (v_shop, v_name, p_amount, COALESCE(p_varies, false), p_due_day, p_every_n, v_start, current_staff())
  RETURNING id INTO v_id;

  PERFORM fn_generate_bills_for_shop(v_shop, v_cur);
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION sp_create_bill_template(text, numeric, boolean, integer, integer, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_create_bill_template(text, numeric, boolean, integer, integer, date) TO gt_owner;

-- Edits the template and every still-unpaid bill it made from the current period on.
CREATE OR REPLACE FUNCTION sp_update_bill_template(p_id uuid, p_name text, p_amount numeric,
    p_varies boolean, p_due_day integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := fn_bill_owner_shop(); t bill_template%ROWTYPE; v_cur date; v_name text;
BEGIN
  SELECT * INTO t FROM bill_template WHERE id = p_id AND shop_id = v_shop FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'That recurring bill does not exist' USING ERRCODE = 'P0001'; END IF;
  IF t.end_period IS NOT NULL THEN
    RAISE EXCEPTION 'That recurring bill has been stopped' USING ERRCODE = 'P0001'; END IF;

  v_name := btrim(COALESCE(p_name, ''));
  IF v_name = '' THEN RAISE EXCEPTION 'Enter a bill name' USING ERRCODE = '23514'; END IF;
  IF p_amount IS NULL OR p_amount < 0 THEN RAISE EXCEPTION 'Enter a valid amount' USING ERRCODE = '23514'; END IF;
  IF p_due_day IS NULL OR p_due_day < 1 OR p_due_day > 31 THEN
    RAISE EXCEPTION 'Pick a due day between 1 and 31' USING ERRCODE = '23514'; END IF;

  v_cur := fn_shop_current_month(v_shop);
  UPDATE bill_template
     SET name = v_name, amount = p_amount, amount_varies = COALESCE(p_varies, false), due_day = p_due_day
   WHERE id = p_id;
  UPDATE bill
     SET name = v_name, amount = p_amount, amount_estimated = COALESCE(p_varies, false),
         due_date = fn_bill_due_date(period, p_due_day)
   WHERE template_id = p_id AND shop_id = v_shop AND paid_at IS NULL AND period >= v_cur;
END $$;
REVOKE ALL ON FUNCTION sp_update_bill_template(uuid, text, numeric, boolean, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_update_bill_template(uuid, text, numeric, boolean, integer) TO gt_owner;

-- Stops the template after p_last (default: this month, so this month's bill is the last one).
CREATE OR REPLACE FUNCTION sp_end_bill_template(p_id uuid, p_last date DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := fn_bill_owner_shop(); t bill_template%ROWTYPE; v_cur date; v_last date;
BEGIN
  SELECT * INTO t FROM bill_template WHERE id = p_id AND shop_id = v_shop FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'That recurring bill does not exist' USING ERRCODE = 'P0001'; END IF;
  IF t.end_period IS NOT NULL THEN
    RAISE EXCEPTION 'That recurring bill was already stopped' USING ERRCODE = 'P0001'; END IF;

  v_cur  := fn_shop_current_month(v_shop);
  v_last := COALESCE(date_trunc('month', p_last)::date, v_cur);
  IF v_last < t.start_period THEN
    RAISE EXCEPTION 'The last month cannot be before the first month of this bill' USING ERRCODE = '23514'; END IF;

  UPDATE bill_template SET end_period = v_last WHERE id = p_id;
  -- Months up to the last one that were never generated (owner away) are still owed.
  PERFORM fn_generate_bills_for_shop(v_shop, v_cur);
END $$;
REVOKE ALL ON FUNCTION sp_end_bill_template(uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_end_bill_template(uuid, date) TO gt_owner;

-- ============================================================================
-- GentsThriftKe — per-shop settings (owner edits through one narrow function)
--
-- Adds the settings the day-close project needs: report email, timezone,
-- opening/closing time and trading days (default_float already exists from 11).
-- Owners stay READ-ONLY on the shop table; the only way to change a setting is
-- sp_update_shop_settings, which is owner-only and validates every field.
-- Attendants can now read only id, name, active, created_at from shop, so the
-- opening float (and any future setting) is not visible to them.
-- Safe to re-run: IF NOT EXISTS / DROP CONSTRAINT IF EXISTS / CREATE OR REPLACE.
-- ============================================================================
BEGIN;
ALTER TABLE shop
  ADD COLUMN IF NOT EXISTS report_email text,
  ADD COLUMN IF NOT EXISTS timezone     text NOT NULL DEFAULT 'Africa/Nairobi',
  ADD COLUMN IF NOT EXISTS open_time    time NOT NULL DEFAULT '09:00',
  ADD COLUMN IF NOT EXISTS close_time   time NOT NULL DEFAULT '22:00',
  ADD COLUMN IF NOT EXISTS trading_days smallint[] NOT NULL DEFAULT '{1,2,3,4,5,6}'; -- ISO 1=Mon..7=Sun

ALTER TABLE shop DROP CONSTRAINT IF EXISTS shop_report_email_fmt;
ALTER TABLE shop ADD CONSTRAINT shop_report_email_fmt CHECK (report_email IS NULL OR
  (length(report_email) <= 254 AND report_email ~ '^[^@[:space:],;<>"]+@[^@[:space:],;<>"]+\.[^@[:space:],;<>"]+$'));
ALTER TABLE shop DROP CONSTRAINT IF EXISTS shop_hours_ok;
ALTER TABLE shop ADD CONSTRAINT shop_hours_ok CHECK (close_time > open_time AND close_time <= time '23:30');
ALTER TABLE shop DROP CONSTRAINT IF EXISTS shop_days_ok;
ALTER TABLE shop ADD CONSTRAINT shop_days_ok CHECK
  (cardinality(trading_days) BETWEEN 1 AND 7 AND trading_days <@ ARRAY[1,2,3,4,5,6,7]::smallint[]);

REVOKE INSERT, UPDATE, DELETE ON shop FROM gt_owner, gt_attendant;   -- explicit: owners stay read-only
REVOKE SELECT ON shop FROM gt_attendant;                             -- finding 1
GRANT  SELECT (id, name, active, created_at) ON shop TO gt_attendant;

CREATE OR REPLACE FUNCTION sp_update_shop_settings(
  p_report_email text, p_default_float numeric, p_open_time time, p_close_time time, p_trading_days integer[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := current_shop(); v_email text := lower(NULLIF(btrim(p_report_email),''));
        v_days smallint[]; o shop%ROWTYPE;
BEGIN
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND role='owner' AND active) THEN
    RAISE EXCEPTION 'Only the owner can change shop settings' USING ERRCODE='42501'; END IF;
  IF v_email IS NOT NULL AND (length(v_email) > 254 OR
     v_email !~ '^[^@[:space:],;<>"]+@[^@[:space:],;<>"]+\.[^@[:space:],;<>"]+$') THEN
    RAISE EXCEPTION 'Enter one valid email address' USING ERRCODE='23514'; END IF;
  IF p_default_float IS NULL OR p_default_float < 0 OR p_default_float > 99999999.99 THEN
    RAISE EXCEPTION 'The opening float must be 0 or more' USING ERRCODE='23514'; END IF;
  IF p_open_time IS NULL OR p_close_time IS NULL OR p_close_time <= p_open_time OR p_close_time > time '23:30' THEN
    RAISE EXCEPTION 'Closing time must be after opening time and no later than 23:30' USING ERRCODE='23514'; END IF;
  SELECT array_agg(DISTINCT d::smallint ORDER BY d::smallint) INTO v_days
    FROM unnest(COALESCE(p_trading_days,'{}')) d WHERE d BETWEEN 1 AND 7;
  IF v_days IS NULL OR cardinality(v_days) <> (SELECT count(DISTINCT d) FROM unnest(p_trading_days) d) THEN
    RAISE EXCEPTION 'Pick at least one trading day (Mon=1 .. Sun=7)' USING ERRCODE='23514'; END IF;

  SELECT * INTO o FROM shop WHERE id = v_shop FOR UPDATE;
  UPDATE shop SET report_email=v_email, default_float=round(p_default_float,2),
                  open_time=p_open_time, close_time=p_close_time, trading_days=v_days WHERE id=v_shop;
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after)     -- no email in the audit (finding 5)
  VALUES ('shop', v_shop::text, 'SETTINGS', current_staff(),
    jsonb_build_object('default_float',o.default_float,'open',o.open_time,'close',o.close_time,'days',o.trading_days),
    jsonb_build_object('default_float',round(p_default_float,2),'open',p_open_time,'close',p_close_time,
                       'days',v_days,'email_changed', v_email IS DISTINCT FROM o.report_email));
  RETURN jsonb_build_object('report_email',v_email,'default_float',round(p_default_float,2),
    'open_time',to_char(p_open_time,'HH24:MI'),'close_time',to_char(p_close_time,'HH24:MI'),
    'trading_days',v_days,'timezone',o.timezone);
END $$;
REVOKE ALL ON FUNCTION sp_update_shop_settings(text,numeric,time,time,integer[]) FROM PUBLIC, gt_attendant;
GRANT EXECUTE ON FUNCTION sp_update_shop_settings(text,numeric,time,time,integer[]) TO gt_owner;
COMMIT;

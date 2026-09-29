-- ============================================================================
-- GentsThriftKe -- GT-SEC-003 follow-up: five more audit_log writers get shop_id.
--
-- 25_audit_log_tenant_scope.sql only fixed the five tables audited through the
-- generic trg_audit() trigger (sale, product, bill, staff, stock_movement).
-- audit_log actually has SEVEN write paths -- six more functions hand-write
-- their own INSERT INTO audit_log, bypassing the trigger entirely, and none of
-- them populated shop_id either:
--   sp_update_shop_settings     -> table_name 'shop',             action SETTINGS
--   sp_record_day_count         -> table_name 'shop_day',         action RECOUNT
--   sp_set_shop_logo            -> table_name 'shop_logo',        action LOGO_SET
--   sp_remove_shop_logo         -> table_name 'shop_logo',        action LOGO_REMOVED
--   sp_request_report           -> table_name 'report_purchase',  action REPORT_REQUESTED
--   sp_decide_report_purchase   -> table_name 'report_purchase',  action REPORT_APPROVED/REJECTED
--   sp_set_operator_key         -> table_name 'operator_secret',  action OPERATOR_KEY_SET
--
-- This was not a security regression when 25_ shipped -- the RLS policy fails
-- closed, so these rows were simply invisible to every owner rather than
-- leaked cross-tenant -- but it was a real completeness gap: these five event
-- types (operator_secret is the one deliberate exception, see below) would
-- never have shown up for any owner, including their own, ever again.
--
-- operator_secret is NOT touched here and correctly stays shop_id IS NULL
-- forever: it is one key for the whole system, not scoped to any shop, same
-- as its RLS is intentionally global (see the audit report's appendix).
--
-- Each of the five functions already has the shop in scope (v_shop, or
-- v_row.shop_id for the report_purchase ones straight off the row) -- this
-- just adds it to the same INSERT already there. Existing rows are backfilled
-- per table_name: 'shop' and 'shop_logo' store the shop's own id as row_id
-- directly; 'shop_day' stores "shop_id:day", so shop_id is the part before
-- the colon; 'report_purchase' stores its own row's id, so it needs a join
-- back to that table, same pattern as 25_.
-- ============================================================================
BEGIN;

UPDATE audit_log a SET shop_id = a.row_id::uuid
  WHERE a.table_name IN ('shop','shop_logo') AND a.shop_id IS NULL;
UPDATE audit_log a SET shop_id = split_part(a.row_id, ':', 1)::uuid
  WHERE a.table_name = 'shop_day' AND a.shop_id IS NULL;
UPDATE audit_log a SET shop_id = rp.shop_id FROM report_purchase rp
  WHERE a.table_name = 'report_purchase' AND a.row_id = rp.id::text AND a.shop_id IS NULL;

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
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after,shop_id)     -- no email in the audit (finding 5)
  VALUES ('shop', v_shop::text, 'SETTINGS', current_staff(),
    jsonb_build_object('default_float',o.default_float,'open',o.open_time,'close',o.close_time,'days',o.trading_days),
    jsonb_build_object('default_float',round(p_default_float,2),'open',p_open_time,'close',p_close_time,
                       'days',v_days,'email_changed', v_email IS DISTINCT FROM o.report_email), v_shop);
  RETURN jsonb_build_object('report_email',v_email,'default_float',round(p_default_float,2),
    'open_time',to_char(p_open_time,'HH24:MI'),'close_time',to_char(p_close_time,'HH24:MI'),
    'trading_days',v_days,'timezone',o.timezone);
END $$;
REVOKE ALL ON FUNCTION sp_update_shop_settings(text,numeric,time,time,integer[]) FROM PUBLIC, gt_attendant;
GRANT EXECUTE ON FUNCTION sp_update_shop_settings(text,numeric,time,time,integer[]) TO gt_owner;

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
    INSERT INTO audit_log (table_name,row_id,action,actor,before,after,shop_id)
    VALUES ('shop_day', v_shop||':'||v_day, 'RECOUNT', v_staff,
            jsonb_build_object('counted_cash',v_cur), jsonb_build_object('counted_cash',round(p_counted,2)), v_shop);
  ELSE RAISE EXCEPTION 'That day has already been counted' USING ERRCODE='P0001';
  END IF;
  RETURN jsonb_build_object('recorded', true);                       -- reveals nothing else
END $$;
REVOKE ALL ON FUNCTION sp_record_day_count(uuid,numeric,timestamptz,date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_record_day_count(uuid,numeric,timestamptz,date) TO gt_owner, gt_attendant;

CREATE OR REPLACE FUNCTION sp_set_shop_logo(p_content_type text, p_data bytea)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := current_shop(); v_old integer;
BEGIN
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND shop_id = v_shop
                                    AND role = 'owner' AND active) THEN
    RAISE EXCEPTION 'Only the owner can change the logo' USING ERRCODE = '42501'; END IF;
  IF p_data IS NULL OR octet_length(p_data) < 32 OR octet_length(p_data) > 262144 THEN
    RAISE EXCEPTION 'The logo must be between 32 bytes and 256 KB' USING ERRCODE = '23514'; END IF;
  -- COALESCE: a NULL type makes every comparison NULL, which must count as "not a picture"
  IF NOT COALESCE((
       (p_content_type = 'image/png'  AND substring(p_data from 1 for 8) = '\x89504e470d0a1a0a'::bytea)
    OR (p_content_type = 'image/jpeg' AND substring(p_data from 1 for 3) = '\xffd8ff'::bytea)
    OR (p_content_type = 'image/webp' AND substring(p_data from 1 for 4) = '\x52494646'::bytea
                                      AND substring(p_data from 9 for 4) = '\x57454250'::bytea)), false) THEN
    RAISE EXCEPTION 'Use a PNG, JPEG or WebP picture' USING ERRCODE = '23514'; END IF;
  SELECT octet_length(data) INTO v_old FROM shop_logo WHERE shop_id = v_shop FOR UPDATE;
  INSERT INTO shop_logo (shop_id, content_type, data, updated_by)
  VALUES (v_shop, p_content_type, p_data, current_staff())
  ON CONFLICT (shop_id) DO UPDATE SET content_type = EXCLUDED.content_type, data = EXCLUDED.data,
        updated_at = now(), updated_by = EXCLUDED.updated_by;
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after,shop_id)     -- no image bytes in the audit
  VALUES ('shop_logo', v_shop::text, 'LOGO_SET', current_staff(),
          CASE WHEN v_old IS NULL THEN NULL ELSE jsonb_build_object('bytes', v_old) END,
          jsonb_build_object('bytes', octet_length(p_data), 'content_type', p_content_type,
                             'sha256_16', left(encode(digest(p_data,'sha256'),'hex'), 16)), v_shop);
  RETURN jsonb_build_object('has_logo', true, 'bytes', octet_length(p_data));
END $$;

CREATE OR REPLACE FUNCTION sp_remove_shop_logo() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_shop uuid := current_shop(); v_old integer;
BEGIN
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND shop_id = v_shop
                                    AND role = 'owner' AND active) THEN
    RAISE EXCEPTION 'Only the owner can change the logo' USING ERRCODE = '42501'; END IF;
  DELETE FROM shop_logo WHERE shop_id = v_shop RETURNING octet_length(data) INTO v_old;
  IF FOUND THEN
    INSERT INTO audit_log (table_name,row_id,action,actor,before,after,shop_id)
    VALUES ('shop_logo', v_shop::text, 'LOGO_REMOVED', current_staff(), jsonb_build_object('bytes', v_old), NULL, v_shop);
  END IF;
  RETURN jsonb_build_object('has_logo', false);
END $$;

REVOKE ALL ON FUNCTION sp_set_shop_logo(text,bytea), sp_remove_shop_logo() FROM PUBLIC, gt_app;
REVOKE ALL ON FUNCTION sp_set_shop_logo(text,bytea), sp_remove_shop_logo() FROM gt_attendant;
GRANT EXECUTE ON FUNCTION sp_set_shop_logo(text,bytea), sp_remove_shop_logo() TO gt_owner;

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
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after,shop_id)
  VALUES ('report_purchase', v_row.id::text, 'REPORT_REQUESTED', current_staff(), NULL,
          jsonb_build_object('amount', v_row.amount, 'mpesa_code', v_row.mpesa_code), v_shop);
  RETURN jsonb_build_object('id', v_row.id, 'status', v_row.status, 'amount', v_row.amount,
                            'mpesa_code', v_row.mpesa_code);
END $$;
REVOKE ALL ON FUNCTION sp_request_report(text) FROM PUBLIC, gt_attendant, gt_app;
GRANT  EXECUTE ON FUNCTION sp_request_report(text) TO gt_owner;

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
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after,shop_id)
  VALUES ('report_purchase', v_row.id::text, CASE WHEN p_approve THEN 'REPORT_APPROVED' ELSE 'REPORT_REJECTED' END, NULL,
          jsonb_build_object('status', 'pending'),
          jsonb_build_object('status', v_row.status, 'operator', v_row.decided_by, 'note', v_row.decision_note,
                             'valid_on', v_row.valid_on), v_row.shop_id);
  RETURN jsonb_build_object('id', v_row.id, 'status', v_row.status, 'valid_on', to_char(v_row.valid_on, 'YYYY-MM-DD'));
END $$;
REVOKE ALL ON FUNCTION sp_decide_report_purchase(uuid,boolean,text,text) FROM PUBLIC, gt_owner, gt_attendant, gt_app;

COMMIT;

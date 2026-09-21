-- ============================================================================
-- GentsThriftKe -- approve paid-report payments from a phone (operator page).
--
-- The operator (the app's owner, not a shop owner) opens /operator on their phone and
-- proves who they are with one long secret key. The key is never stored: only a bcrypt
-- hash of it, in operator_secret, which no app role can read or write. The API (gt_app)
-- may call exactly two functions -- list the waiting payments, and decide one -- and
-- each of them checks the key again inside the database. Nothing here gives shop
-- owners or attendants any new power: their sessions run as gt_owner / gt_attendant,
-- which have no EXECUTE on these functions.
--
-- The key is set (and can be replaced) only from an admin connection:
--   node --env-file=.env operator-reports.mjs set-key
--
-- Needs 17_report_paywall.sql. Safe to re-run.
-- ============================================================================
BEGIN;

CREATE TABLE IF NOT EXISTS operator_secret (
  id        smallint PRIMARY KEY CHECK (id = 1),          -- exactly one operator key
  key_hash  text NOT NULL,
  set_at    timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE operator_secret ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON operator_secret FROM PUBLIC, gt_owner, gt_attendant, gt_app;

-- admin only: store (or replace) the key. Keys are long random strings; short ones are refused.
CREATE OR REPLACE FUNCTION sp_operator_set_key(p_key text) RETURNS void
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE v_key text := upper(regexp_replace(COALESCE(p_key, ''), '[\s-]', '', 'g'));
BEGIN
  IF length(v_key) < 20 THEN RAISE EXCEPTION 'The operator key must be at least 20 characters' USING ERRCODE = '23514'; END IF;
  INSERT INTO operator_secret (id, key_hash) VALUES (1, crypt(v_key, gen_salt('bf', 10)))
  ON CONFLICT (id) DO UPDATE SET key_hash = EXCLUDED.key_hash, set_at = now();
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after)
  VALUES ('operator_secret', '1', 'OPERATOR_KEY_SET', NULL, NULL, jsonb_build_object('length', length(v_key)));   -- never the key
END $$;

-- true only when a key has been set and p_key matches it (spaces, dashes and case are ignored)
CREATE OR REPLACE FUNCTION fn_operator_ok(p_key text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT COALESCE((SELECT key_hash = crypt(upper(regexp_replace(COALESCE(p_key, ''), '[\s-]', '', 'g')), key_hash)
                     FROM operator_secret WHERE id = 1), false) $$;

-- the waiting payments (oldest first) and the last few decisions
CREATE OR REPLACE FUNCTION sp_operator_report_list(p_key text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT fn_operator_ok(p_key) THEN RAISE EXCEPTION 'That operator key was not accepted' USING ERRCODE = '42501'; END IF;
  RETURN jsonb_build_object(
    'pending', COALESCE((SELECT jsonb_agg(jsonb_build_object(
        'id', rp.id, 'shop', sh.name, 'owner', st.name, 'phone', st.phone, 'code', rp.mpesa_code,
        'amount', rp.amount, 'requested_at', rp.requested_at, 'timezone', sh.timezone) ORDER BY rp.requested_at)
      FROM report_purchase rp JOIN shop sh ON sh.id = rp.shop_id JOIN staff st ON st.id = rp.requested_by
     WHERE rp.status = 'pending'), '[]'::jsonb),
    'recent', COALESCE((SELECT jsonb_agg(x ORDER BY (x->>'decided_at') DESC, (x->>'requested_at') DESC) FROM (
        SELECT jsonb_build_object('id', rp.id, 'status', rp.status, 'shop', sh.name, 'code', rp.mpesa_code,
               'amount', rp.amount, 'decided_at', rp.decided_at, 'valid_on', to_char(rp.valid_on,'YYYY-MM-DD'),
               'note', rp.decision_note, 'decided_by', rp.decided_by, 'requested_at', rp.requested_at) AS x
          FROM report_purchase rp JOIN shop sh ON sh.id = rp.shop_id
         WHERE rp.status <> 'pending' ORDER BY rp.decided_at DESC, rp.requested_at DESC LIMIT 10) r), '[]'::jsonb));
END $$;

-- approve or reject one payment; the rules (pending only, a reason for rejections, the day the pass is
-- for) are the same ones the laptop tool uses, because this calls the same function
CREATE OR REPLACE FUNCTION sp_operator_report_decide(p_key text, p_id uuid, p_approve boolean, p_note text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT fn_operator_ok(p_key) THEN RAISE EXCEPTION 'That operator key was not accepted' USING ERRCODE = '42501'; END IF;
  RETURN sp_decide_report_purchase(p_id, p_approve, p_note, 'operator page');
END $$;

REVOKE ALL ON FUNCTION sp_operator_set_key(text), fn_operator_ok(text) FROM PUBLIC, gt_owner, gt_attendant, gt_app;
REVOKE ALL ON FUNCTION sp_operator_report_list(text), sp_operator_report_decide(text,uuid,boolean,text)
  FROM PUBLIC, gt_owner, gt_attendant, gt_app;
GRANT EXECUTE ON FUNCTION sp_operator_report_list(text), sp_operator_report_decide(text,uuid,boolean,text) TO gt_app;
COMMIT;

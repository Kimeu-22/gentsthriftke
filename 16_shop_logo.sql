-- ============================================================================
-- GentsThriftKe -- per-shop logo. Table is separate from shop; nobody has direct
-- write access; the owner sets/removes it through sp_* functions (audited without bytes).
-- Safe to re-run.
-- ============================================================================
BEGIN;
CREATE TABLE IF NOT EXISTS shop_logo (
  shop_id      uuid PRIMARY KEY REFERENCES shop(id),
  content_type text  NOT NULL CHECK (content_type IN ('image/png','image/jpeg','image/webp')),
  data         bytea NOT NULL CHECK (octet_length(data) BETWEEN 32 AND 262144),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  updated_by   uuid NOT NULL REFERENCES staff(id));
ALTER TABLE shop_logo ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_read_shop_logo ON shop_logo;
CREATE POLICY owner_read_shop_logo ON shop_logo FOR SELECT TO gt_owner USING (shop_id = current_shop());
REVOKE ALL ON shop_logo FROM PUBLIC, gt_owner, gt_attendant;
GRANT SELECT ON shop_logo TO gt_owner;              -- no writes; attendants read only through fn_shop_logo()

-- replaces the stub from 15_ (R1 keeps working either way)
CREATE OR REPLACE FUNCTION fn_shop_has_logo(p_shop uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = public, pg_temp AS
$$ SELECT EXISTS (SELECT 1 FROM shop_logo WHERE shop_id = p_shop) $$;
REVOKE ALL ON FUNCTION fn_shop_has_logo(uuid) FROM PUBLIC, gt_owner, gt_attendant, gt_app;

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
  INSERT INTO audit_log (table_name,row_id,action,actor,before,after)     -- no image bytes in the audit
  VALUES ('shop_logo', v_shop::text, 'LOGO_SET', current_staff(),
          CASE WHEN v_old IS NULL THEN NULL ELSE jsonb_build_object('bytes', v_old) END,
          jsonb_build_object('bytes', octet_length(p_data), 'content_type', p_content_type,
                             'sha256_16', left(encode(digest(p_data,'sha256'),'hex'), 16)));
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
    INSERT INTO audit_log (table_name,row_id,action,actor,before,after)
    VALUES ('shop_logo', v_shop::text, 'LOGO_REMOVED', current_staff(), jsonb_build_object('bytes', v_old), NULL);
  END IF;
  RETURN jsonb_build_object('has_logo', false);
END $$;

-- Readable by any active member of the shop, as a data URI (no Authorization header needed on an <img>).
CREATE OR REPLACE FUNCTION fn_shop_logo() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT COALESCE(
    (SELECT jsonb_build_object('has_logo', true, 'content_type', l.content_type, 'updated_at', l.updated_at,
              'data_uri', 'data:' || l.content_type || ';base64,' || replace(encode(l.data,'base64'), E'\n', ''))
       FROM shop_logo l
      WHERE l.shop_id = current_shop()
        AND EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND shop_id = l.shop_id AND active)),
    jsonb_build_object('has_logo', false)) $$;

REVOKE ALL ON FUNCTION sp_set_shop_logo(text,bytea), sp_remove_shop_logo(), fn_shop_logo() FROM PUBLIC, gt_app;
REVOKE ALL ON FUNCTION sp_set_shop_logo(text,bytea), sp_remove_shop_logo() FROM gt_attendant;
GRANT EXECUTE ON FUNCTION sp_set_shop_logo(text,bytea), sp_remove_shop_logo() TO gt_owner;
GRANT EXECUTE ON FUNCTION fn_shop_logo() TO gt_owner, gt_attendant;
COMMIT;

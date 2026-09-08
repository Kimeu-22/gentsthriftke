-- ============================================================================
-- GentsThriftKe — fn_authenticate_staff now also returns phone
--
-- The login response started including the caller's own phone number (so
-- the app can show/prefill it for self-service profile edits), but the
-- SECURITY DEFINER function login reads from was never updated to select it.
-- ============================================================================

BEGIN;

-- CREATE OR REPLACE cannot change a function's return columns; the old
-- 4-column version must be dropped first.
DROP FUNCTION IF EXISTS fn_authenticate_staff(text, text);

CREATE FUNCTION fn_authenticate_staff(p_phone text, p_pin text)
RETURNS TABLE(id uuid, name text, phone text, role staff_role, shop_id uuid)
LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT s.id, s.name, s.phone, s.role, s.shop_id
  FROM staff s
  WHERE s.phone = p_phone AND s.active AND s.pin_hash = crypt(p_pin, s.pin_hash);
$$;
REVOKE ALL ON FUNCTION fn_authenticate_staff(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_authenticate_staff(text, text) TO gt_app;

COMMIT;

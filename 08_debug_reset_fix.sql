-- ============================================================================
-- GentsThriftKe — fix the local dev PIN-recovery route
--
-- staff now has row-level security. The old /debug/reset-owner route ran a
-- bare UPDATE as gt_app with no session context, so current_staff() was
-- NULL, every staff RLS policy filtered it out, and the UPDATE silently
-- matched zero rows — no error, no effect, but the route still reported
-- success. It also targeted WHERE role='owner' with no shop filter, which
-- would have reset every shop's owner at once now that shops exist.
--
-- Fixed by a narrow SECURITY DEFINER function scoped to one phone number.
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION fn_debug_reset_pin(p_phone text)
RETURNS TABLE(id uuid, name text, role staff_role)
LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $$
  UPDATE staff SET pin_hash = crypt('1234', gen_salt('bf'))
  WHERE phone = p_phone
  RETURNING staff.id, staff.name, staff.role;
$$;
REVOKE ALL ON FUNCTION fn_debug_reset_pin(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_debug_reset_pin(text) TO gt_app;

COMMIT;

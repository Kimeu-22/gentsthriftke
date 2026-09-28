-- ============================================================================
-- GentsThriftKe — deactivation takes effect at once (GT-UAT-003)
--
-- Previously deactivation only blocked new sign-ins; a token issued before
-- stayed valid for up to 30 days and kept reading the catalogue and
-- recording sales/write-offs. current_shop() keeps its existing contract
-- (NULL means "not allowed", relied on directly by fn_report/fn_day_summary
-- and their own tests -- do not make this raise) and just adds the missing
-- active check.
--
-- Reads that filter by shop_id = current_shop() (product, staff, bill, ...)
-- correctly see nothing once this NULLs out for a deactivated session.
-- Writes are already covered too, with no new code needed: trg_set_shop_id
-- (below, unchanged) already raises 42501 "No shop context for this
-- session" whenever it can't resolve a shop_id, and 42501 is already mapped
-- by toHttp() to a 403 (retryable:false), so a deactivated attendant's
-- queued offline sale is cleanly rejected rather than retried forever.
-- ============================================================================

CREATE OR REPLACE FUNCTION current_shop() RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT shop_id FROM staff WHERE id = current_staff() AND active;
$$;
GRANT EXECUTE ON FUNCTION current_shop() TO gt_owner, gt_attendant;

-- A handful of policies key off current_staff() alone and never call
-- current_shop() at all (own-sales/payment/shift reads, closing a shift,
-- self-service profile updates) -- those kept working with a stale token
-- too, since deactivation never touched them.
CREATE OR REPLACE FUNCTION current_staff_active() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM staff WHERE id = current_staff() AND active);
$$;
GRANT EXECUTE ON FUNCTION current_staff_active() TO gt_owner, gt_attendant;

DROP POLICY IF EXISTS att_read_own_sales ON sale;
CREATE POLICY att_read_own_sales ON sale FOR SELECT TO gt_attendant
  USING (staff_id = current_staff() AND occurred_at >= date_trunc('day', now())
         AND current_staff_active());

DROP POLICY IF EXISTS att_read_own_pay ON payment;
CREATE POLICY att_read_own_pay ON payment FOR SELECT TO gt_attendant
  USING (staff_id = current_staff() AND received_at >= date_trunc('day', now())
         AND current_staff_active());

DROP POLICY IF EXISTS att_own_shift ON shift;
CREATE POLICY att_own_shift ON shift FOR SELECT TO gt_attendant
  USING (staff_id = current_staff() AND current_staff_active());

-- Closing a shift is an UPDATE, so it never went through trg_set_shop_id
-- (BEFORE INSERT only) -- this one was still wide open with a stale token.
DROP POLICY IF EXISTS att_close_shift ON shift;
CREATE POLICY att_close_shift ON shift FOR UPDATE TO gt_attendant
  USING (staff_id = current_staff() AND closed_at IS NULL AND current_staff_active())
  WITH CHECK (staff_id = current_staff() AND closed_at IS NOT NULL AND current_staff_active());

-- Same reason: self-service PIN/name/phone changes are an UPDATE too. Safe
-- for owners as well as attendants -- nothing in this app ever sets an
-- owner's own active to false, so this never affects a real owner login.
DROP POLICY IF EXISTS self_update_staff ON staff;
CREATE POLICY self_update_staff ON staff FOR UPDATE TO gt_owner, gt_attendant
  USING (id = current_staff() AND current_staff_active())
  WITH CHECK (id = current_staff() AND current_staff_active());

-- ============================================================================
-- The gap above (RLS + trg_set_shop_id) only covers writes that let the
-- trigger fill shop_id from current_shop(). sp_record_sale, sp_void_sale and
-- sp_receive_stock are SECURITY DEFINER and resolve their own shop directly
-- from the p_staff/p_actor parameter (SELECT shop_id FROM staff WHERE id =
-- ...), then INSERT it explicitly -- so trg_set_shop_id's "only fills when
-- absent" never engages and none of them ever call current_shop() at all.
-- Caught by testing this fix end to end, not by reading the trigger: a
-- deactivated attendant's queued sale went through exactly as before.
-- sp_void_sale/sp_receive_stock are owner-only today (nothing in this app
-- can deactivate an owner), so the live exploit is sp_record_sale alone --
-- the other two are fixed for the same reason current_shop() itself checks
-- "no session" separately from "inactive": consistency, not a live gap.
-- ============================================================================

CREATE OR REPLACE FUNCTION sp_record_sale(
  p_client_uuid uuid,
  p_staff       uuid,
  p_lines       jsonb,
  p_payments    jsonb,
  p_customer    text    DEFAULT NULL,
  p_phone       text    DEFAULT NULL,
  p_occurred_at timestamptz DEFAULT now(),
  p_note        text    DEFAULT NULL,
  p_discount    numeric DEFAULT 0,        -- KES knocked off the whole sale (not a payment, not a debt)
  p_discount_reason text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_sale     uuid;
  v_shift    uuid;
  v_shop     uuid;
  v_line     jsonb;
  v_pay      jsonb;
  v_pid      uuid;
  v_qty      integer;
  v_onhand   integer;
  v_cost     numeric(10,2);
  v_name     text;
  v_total    numeric := 0;
  v_disc     numeric := round(COALESCE(p_discount, 0), 2);
  v_reason   text := NULLIF(btrim(COALESCE(p_discount_reason, '')), '');
BEGIN
  SELECT id INTO v_sale FROM sale WHERE client_uuid = p_client_uuid;
  IF FOUND THEN RETURN v_sale; END IF;

  IF jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'A sale needs at least one item' USING ERRCODE = '23514';
  END IF;

  IF v_disc < 0 THEN
    RAISE EXCEPTION 'A discount cannot be negative' USING ERRCODE = '23514';
  END IF;
  -- a queued offline sale must never be lost over a missing reason: keep it and flag it
  IF v_disc > 0 AND v_reason IS NULL THEN v_reason := 'No reason given'; END IF;
  IF v_disc = 0 THEN v_reason := NULL; END IF;

  SELECT shop_id INTO v_shop FROM staff WHERE id = p_staff AND active;
  IF v_shop IS NULL THEN
    RAISE EXCEPTION 'Not an active staff member of this shop' USING ERRCODE = '42501';
  END IF;

  SELECT id INTO v_shift FROM shift WHERE staff_id = p_staff AND closed_at IS NULL;

  INSERT INTO sale (client_uuid, staff_id, shop_id, shift_id, customer_name, customer_phone,
                    occurred_at, note, discount, discount_reason)
  VALUES (p_client_uuid, p_staff, v_shop, v_shift, NULLIF(btrim(p_customer),''),
          NULLIF(btrim(p_phone),''), p_occurred_at, NULLIF(btrim(p_note),''), v_disc, v_reason)
  RETURNING id INTO v_sale;

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    v_pid := (v_line->>'product_id')::uuid;
    v_qty := (v_line->>'qty')::int;

    -- Lock the product row so two phones selling the last shacket at the same
    -- moment serialise instead of both succeeding. Scoped to this staff
    -- member's own shop: a sale can never reference another shop's product.
    SELECT name INTO v_name FROM product WHERE id = v_pid AND shop_id = v_shop FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Unknown product %', v_pid USING ERRCODE = '23503';
    END IF;

    v_onhand := fn_on_hand(v_pid);
    IF v_onhand < v_qty THEN
      RAISE EXCEPTION 'Only % of % left in stock, tried to sell %',
        v_onhand, v_name, v_qty USING ERRCODE = 'P0001';
    END IF;

    v_cost := fn_avg_cost(v_pid, p_occurred_at);

    INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
    VALUES (v_sale, v_pid, v_qty, (v_line->>'unit_price')::numeric, v_cost);
    v_total := v_total + v_qty * (v_line->>'unit_price')::numeric;

    INSERT INTO stock_movement (product_id, qty_delta, reason, sale_id, staff_id, shop_id, occurred_at)
    VALUES (v_pid, -v_qty, 'sale', v_sale, p_staff, v_shop, p_occurred_at);
  END LOOP;

  IF v_disc > v_total THEN
    RAISE EXCEPTION 'The discount cannot be more than the total of the sale' USING ERRCODE = '23514';
  END IF;

  FOR v_pay IN SELECT * FROM jsonb_array_elements(COALESCE(p_payments,'[]'::jsonb)) LOOP
    INSERT INTO payment (sale_id, client_uuid, method, amount, staff_id, shop_id, shift_id,
                         received_at, mpesa_ref)
    VALUES (v_sale, (v_pay->>'client_uuid')::uuid, (v_pay->>'method')::pay_method,
            (v_pay->>'amount')::numeric, p_staff, v_shop, v_shift, p_occurred_at,
            NULLIF(v_pay->>'mpesa_ref',''))
    ON CONFLICT (client_uuid) DO NOTHING;
  END LOOP;

  RETURN v_sale;
END;
$$;
REVOKE ALL ON FUNCTION sp_record_sale(uuid,uuid,jsonb,jsonb,text,text,timestamptz,text,numeric,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_record_sale(uuid,uuid,jsonb,jsonb,text,text,timestamptz,text,numeric,text) TO gt_owner, gt_attendant;

-- NOT the 06_ (uuid,uuid,text) signature -- 13_cash_out.sql already DROPPED that one and
-- replaced it with this 4-arg version (optional cash refund). Recreating the 3-arg one here
-- would resurrect a dropped overload and make every call ambiguous (found by actually
-- running the SQL suites: "function sp_void_sale(uuid, unknown, unknown) is not unique").
CREATE OR REPLACE FUNCTION sp_void_sale(p_sale uuid, p_actor uuid, p_reason text, p_refund numeric DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE r record; v_shop uuid; v_cash numeric;
BEGIN
  IF current_staff() IS NOT NULL AND p_actor IS DISTINCT FROM current_staff() THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE='42501'; END IF;      -- hardening (finding 6)
  IF COALESCE(btrim(p_reason),'') = '' THEN RAISE EXCEPTION 'A void needs a reason' USING ERRCODE='23514'; END IF;
  SELECT shop_id INTO v_shop FROM staff WHERE id = p_actor AND active;
  IF v_shop IS NULL OR NOT EXISTS (SELECT 1 FROM sale WHERE id = p_sale AND shop_id = v_shop) THEN
    RAISE EXCEPTION 'That sale is not open to voiding' USING ERRCODE='P0001'; END IF;
  IF (SELECT status FROM sale WHERE id = p_sale FOR UPDATE) IS DISTINCT FROM 'complete' THEN
    RAISE EXCEPTION 'That sale is not open to voiding' USING ERRCODE='P0001'; END IF;
  FOR r IN SELECT product_id, qty FROM sale_line WHERE sale_id = p_sale LOOP
    INSERT INTO stock_movement (product_id,qty_delta,unit_cost,reason,sale_id,staff_id,shop_id,note)
    VALUES (r.product_id, r.qty, fn_avg_cost(r.product_id), 'sale_void', p_sale, p_actor, v_shop, 'Void: '||p_reason);
  END LOOP;
  UPDATE sale SET status='void', voided_by=p_actor, voided_at=now(), void_reason=p_reason WHERE id = p_sale;
  IF p_refund IS NOT NULL AND p_refund > 0 THEN
    SELECT COALESCE(SUM(amount),0) INTO v_cash FROM payment WHERE sale_id = p_sale AND method='cash';
    IF p_refund > v_cash THEN
      RAISE EXCEPTION 'The refund cannot be more than the cash paid on that sale (KES %)', v_cash USING ERRCODE='23514'; END IF;
    INSERT INTO cash_out (client_uuid,shop_id,amount,reason,note,sale_id,staff_id,shift_id,occurred_at)
    VALUES (gen_random_uuid(), v_shop, round(p_refund,2), 'refund', 'Void: '||p_reason, p_sale, p_actor,
            (SELECT id FROM shift WHERE staff_id=p_actor AND closed_at IS NULL), now());
  END IF;
END $$;
REVOKE EXECUTE ON FUNCTION sp_void_sale(uuid,uuid,text,numeric) FROM PUBLIC, gt_attendant;
GRANT  EXECUTE ON FUNCTION sp_void_sale(uuid,uuid,text,numeric) TO gt_owner;

CREATE OR REPLACE FUNCTION sp_receive_stock(
  p_client_uuid uuid, p_product uuid, p_qty integer, p_unit_cost numeric,
  p_staff uuid, p_occurred_at timestamptz DEFAULT now(), p_note text DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_id bigint; v_shop uuid;
BEGIN
  SELECT id INTO v_id FROM stock_movement WHERE client_uuid = p_client_uuid;
  IF FOUND THEN RETURN v_id; END IF;
  IF p_qty <= 0 THEN
    RAISE EXCEPTION 'Received quantity must be positive' USING ERRCODE='23514';
  END IF;

  SELECT shop_id INTO v_shop FROM staff WHERE id = p_staff AND active;
  IF v_shop IS NULL OR NOT EXISTS (
       SELECT 1 FROM product WHERE id = p_product AND shop_id = v_shop) THEN
    RAISE EXCEPTION 'Unknown product' USING ERRCODE = '23503';
  END IF;

  INSERT INTO stock_movement (client_uuid, product_id, qty_delta, unit_cost,
                              reason, staff_id, shop_id, occurred_at, note)
  VALUES (p_client_uuid, p_product, p_qty, p_unit_cost, 'delivery', p_staff,
          v_shop, p_occurred_at, p_note)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION sp_receive_stock(uuid,uuid,integer,numeric,uuid,timestamptz,text) FROM PUBLIC, gt_attendant;
GRANT EXECUTE ON FUNCTION sp_receive_stock(uuid,uuid,integer,numeric,uuid,timestamptz,text) TO gt_owner;

-- ============================================================================
-- Telling a deactivated attendant the truth at sign-in, without telling an
-- attacker anything. fn_authenticate_staff already refuses a deactivated
-- account (WHERE ... AND active), same as a wrong phone or PIN -- /auth/login
-- cannot tell those apart today, so it says "Wrong phone or PIN" every time.
-- This only fires when the PHONE AND PIN ARE BOTH CORRECT for an inactive
-- row: someone who does not know the PIN learns nothing new, but the
-- account's own former holder gets told why, not a generic auth error.
-- Called from gt_app directly, before any SET LOCAL ROLE, same as
-- fn_authenticate_staff itself.
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_login_deactivated(p_phone text, p_pin text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1 FROM staff WHERE phone = p_phone AND NOT active AND pin_hash = crypt(p_pin, pin_hash)
  );
$$;
REVOKE ALL ON FUNCTION fn_login_deactivated(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_login_deactivated(text, text) TO gt_app;

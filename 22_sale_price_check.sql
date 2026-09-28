-- ============================================================================
-- GentsThriftKe -- close GT-SEC-001: sp_record_sale no longer trusts the client's
-- unit_price.
--
-- Before this file, a line's unit_price came straight from the phone's JSON with no
-- check against the catalogue -- an attendant (or a compromised phone) could record a
-- real sale, collect the real cash, and log a token price, pocketing the difference
-- while stock still left the shelf and the ledger still balanced internally.
--
-- The fix: unit_price is now always product.sell_price, read server-side at the same
-- FOR UPDATE lock that already resolves the product row. The existing discount /
-- discount_reason mechanism (19_sale_discount.sql) remains the only sanctioned way to
-- charge a customer less than the catalogue price -- it is already audited, already
-- shown to the owner, and this closes the second, unaudited path to the same effect
-- instead of adding a third mechanism. A client-supplied unit_price is now ignored.
--
-- This is a copy of sp_record_sale from 20_deactivation_takes_effect.sql (the most
-- recent prior copy -- it added the "must be an active staff member" check on top of
-- 19_sale_discount.sql's discount fields) with that one change: never re-run
-- 06_/14_/15_/19_/20_ after this file on a live database. Safe to re-run this file.
-- ============================================================================
BEGIN;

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
  v_price    numeric(10,2);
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
    -- The row's own sell_price is read here too: GT-SEC-001 -- a sale's price
    -- is never trusted from the client, only the catalogue price at the
    -- moment of the sale. Any legitimate reduction goes through the sale's
    -- own discount / discount_reason, never a per-line override.
    SELECT name, sell_price INTO v_name, v_price FROM product WHERE id = v_pid AND shop_id = v_shop FOR UPDATE;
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
    VALUES (v_sale, v_pid, v_qty, v_price, v_cost);
    v_total := v_total + v_qty * v_price;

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
COMMIT;

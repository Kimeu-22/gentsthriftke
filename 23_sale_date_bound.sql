-- ============================================================================
-- GentsThriftKe -- close GT-SEC-002: sp_record_sale no longer trusts the client's
-- occurred_at, for an attendant.
--
-- Before this file, an attendant could record a sale as having happened 90 days
-- ago (landing it in an already-reconciled shift or day-count with no way for the
-- owner to notice it was added after the fact) or a week in the future (pushing
-- it out of today's numbers entirely). The RLS policy att_write_sales in
-- 03_security.sql claims a bound, but sp_record_sale is SECURITY DEFINER, owned by
-- the same role that owns the sale table, and no tenant table has FORCE ROW LEVEL
-- SECURITY set -- so that policy is dead code for the one path that actually
-- writes a sale. See security/reports/2026-09-28-audit.md (GT-SEC-002) for the
-- full root-cause writeup.
--
-- The fix (Kimsy's call, 2026-09-28): a GENEROUS window, not the RLS policy's
-- literal "today minus one hour" -- this app's offline queue (public/sync.js) has
-- no expiry and keeps retrying indefinitely, so a phone with patchy signal can
-- legitimately sync a real sale a day or more after it happened. -72h / +15min
-- still closes both proven attacks (90 days back, 7 days forward) without
-- rejecting a real delayed sync from the field, and there is no owner-side
-- correction path today for a sale that fails to sync.
--
-- This bound applies to ATTENDANTS ONLY, matching the existing security model:
-- owner_all_sale already grants gt_owner unrestricted access to the sale table
-- (USING (true) WITH CHECK (true)) -- owners were never date-restricted, even at
-- the RLS layer, so this does not change owner behaviour at all.
--
-- The RLS policy is also updated to the same window, for defense-in-depth
-- consistency (it stays inert for sp_record_sale today, but would start
-- enforcing this bound the moment FORCE ROW LEVEL SECURITY is ever turned on,
-- which the audit report flags as a separate, bigger decision -- GT-SEC-003/004).
--
-- The bound only applies to a real live-app call, not a trusted admin script:
-- uat/sql/demo_seed.sql deliberately backdates realistic attendant sales across
-- ~6 weeks, connected via UAT_ADMIN_DATABASE_URL, same as backfill-sales-entry.mjs
-- already bypasses sp_record_sale entirely for the same reason.
--
-- This is signalled by the app.live_call GUC, which server.js's asStaff() sets
-- on every real request (see the comment there) -- NOT by session_user or the
-- connecting Postgres role, which was this migration's first version and was
-- wrong: CI's own test job runs this server connected as the postgres
-- superuser rather than gt_app (a legitimate simplification for a disposable
-- database), so a session_user check silently never fired there, and inside a
-- SECURITY DEFINER function current_user/current_role always report the
-- function's OWNER, never what the caller's SET LOCAL ROLE established -- so
-- neither reflects "was this really asStaff() calling in". A custom GUC is
-- the one thing that survives the SECURITY DEFINER boundary intact, exactly
-- like app.staff_id already does for current_staff().
--
-- This is a copy of sp_record_sale from 22_sale_price_check.sql (already on
-- main) with that one change: never re-run 06_/14_/15_/19_/20_/22_ after this
-- file on a live database. Safe to re-run this file.
-- ============================================================================
BEGIN;

DROP POLICY IF EXISTS att_write_sales ON sale;
CREATE POLICY att_write_sales ON sale FOR INSERT TO gt_attendant
  WITH CHECK (staff_id = current_staff()
              AND occurred_at >= now() - interval '72 hours'
              AND occurred_at <= now() + interval '15 minutes'
              AND status = 'complete');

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
  v_role     staff_role;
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

  SELECT shop_id, role INTO v_shop, v_role FROM staff WHERE id = p_staff AND active;
  IF v_shop IS NULL THEN
    RAISE EXCEPTION 'Not an active staff member of this shop' USING ERRCODE = '42501';
  END IF;

  -- GT-SEC-002: an attendant's occurred_at is bounded to a generous window around
  -- now, wide enough for a real offline sync delay. Owners are never bounded here,
  -- matching owner_all_sale's unrestricted access to the sale table. Only a real
  -- live-app call is bounded (app.live_call, set by asStaff() in server.js) --
  -- see the file header for why demo_seed.sql and any future admin backfill
  -- must stay exempt, and why this isn't session_user or current_user/role.
  IF v_role = 'attendant' AND current_setting('app.live_call', true) = 'true' AND (
       p_occurred_at < now() - interval '72 hours' OR
       p_occurred_at > now() + interval '15 minutes'
     ) THEN
    RAISE EXCEPTION 'That sale''s date is too far from now to record -- check the phone''s clock' USING ERRCODE = '23514';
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

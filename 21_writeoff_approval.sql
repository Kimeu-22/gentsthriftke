-- ============================================================================
-- GentsThriftKe — attendant write-offs, flagged for owner approval (GT-UAT-004)
--
-- Decision (Kimsy, 2026-09-26): attendants keep the convenience of recording
-- a write-off on the spot, but it is not final until the owner approves it.
-- Stock does NOT come off on-hand when the attendant submits it -- only when
-- the owner approves. Rejecting leaves stock exactly as it was.
--
-- The owner's own write-off stays on its existing, immediate path (server.js
-- branches on role) -- this control is about attendant accountability, not
-- about slowing the owner down.
--
-- Enforced at the database layer, not a server.js `if`: the attendant's
-- direct INSERT policy on stock_movement is narrowed to reason = 'sale'
-- only, so an attendant can no longer create a write_off movement directly
-- at all. Every attendant write-off must go through sp_request_writeoff.
-- ============================================================================

CREATE TABLE IF NOT EXISTS writeoff_request (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_uuid   uuid NOT NULL UNIQUE,
  shop_id       uuid NOT NULL REFERENCES shop(id),
  product_id    uuid NOT NULL REFERENCES product(id),
  qty           integer NOT NULL CHECK (qty > 0),
  note          text,
  requested_by  uuid NOT NULL REFERENCES staff(id),
  requested_at  timestamptz NOT NULL DEFAULT now(),
  status        text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected')),
  decided_by    uuid REFERENCES staff(id),
  decided_at    timestamptz,
  decision_note text,
  movement_id   bigint REFERENCES stock_movement(id)
);
ALTER TABLE writeoff_request ENABLE ROW LEVEL SECURITY;
CREATE POLICY owner_read_writeoff_request ON writeoff_request FOR SELECT TO gt_owner
  USING (shop_id = current_shop());
REVOKE ALL ON writeoff_request FROM PUBLIC, gt_owner, gt_attendant;
GRANT SELECT ON writeoff_request TO gt_owner;

-- Attendant submits: idempotent on client_uuid, never touches stock_movement.
CREATE OR REPLACE FUNCTION sp_request_writeoff(p_client_uuid uuid, p_actor uuid, p_product uuid,
                                                p_qty integer, p_note text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_id uuid; v_shop uuid;
BEGIN
  SELECT id INTO v_id FROM writeoff_request WHERE client_uuid = p_client_uuid;
  IF FOUND THEN RETURN v_id; END IF;

  IF current_staff() IS NOT NULL AND p_actor IS DISTINCT FROM current_staff() THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;

  SELECT shop_id INTO v_shop FROM staff WHERE id = p_actor AND active;
  IF v_shop IS NULL THEN
    RAISE EXCEPTION 'Not an active staff member of this shop' USING ERRCODE = '42501';
  END IF;

  IF p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'Quantity must be positive' USING ERRCODE = '23514';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM product WHERE id = p_product AND shop_id = v_shop) THEN
    RAISE EXCEPTION 'Unknown product' USING ERRCODE = '23503';
  END IF;

  INSERT INTO writeoff_request (client_uuid, shop_id, product_id, qty, note, requested_by)
  VALUES (p_client_uuid, v_shop, p_product, p_qty, NULLIF(btrim(COALESCE(p_note, '')), ''), p_actor)
  RETURNING id INTO v_id;

  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION sp_request_writeoff(uuid,uuid,uuid,integer,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_request_writeoff(uuid,uuid,uuid,integer,text) TO gt_attendant;

-- Owner decides: approve creates the real stock_movement (attributed to the
-- REQUESTING attendant, not the owner -- accountability stays with whoever
-- found the issue); reject just records the refusal. Either way, once.
CREATE OR REPLACE FUNCTION sp_decide_writeoff(p_request uuid, p_actor uuid, p_approve boolean, p_note text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE r writeoff_request%ROWTYPE; v_shop uuid; v_movement bigint; v_note text;
BEGIN
  IF current_staff() IS NOT NULL AND p_actor IS DISTINCT FROM current_staff() THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;

  SELECT shop_id INTO v_shop FROM staff WHERE id = p_actor AND active AND role = 'owner';
  IF v_shop IS NULL THEN
    RAISE EXCEPTION 'Only the owner can decide a write-off request' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO r FROM writeoff_request WHERE id = p_request AND shop_id = v_shop FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That write-off request does not exist' USING ERRCODE = 'P0001';
  END IF;
  IF r.status <> 'pending' THEN
    RAISE EXCEPTION 'That request was already decided' USING ERRCODE = 'P0001';
  END IF;

  v_note := NULLIF(btrim(COALESCE(p_note, '')), '');

  IF p_approve THEN
    INSERT INTO stock_movement (product_id, qty_delta, reason, staff_id, shop_id, note)
    VALUES (r.product_id, -r.qty, 'write_off', r.requested_by, v_shop, r.note)
    RETURNING id INTO v_movement;
    UPDATE writeoff_request
       SET status = 'approved', decided_by = p_actor, decided_at = now(),
           decision_note = v_note, movement_id = v_movement
     WHERE id = p_request;
  ELSE
    IF v_note IS NULL THEN
      RAISE EXCEPTION 'Say why this write-off is refused' USING ERRCODE = '23514';
    END IF;
    UPDATE writeoff_request
       SET status = 'rejected', decided_by = p_actor, decided_at = now(), decision_note = v_note
     WHERE id = p_request;
  END IF;
END $$;
REVOKE ALL ON FUNCTION sp_decide_writeoff(uuid,uuid,boolean,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sp_decide_writeoff(uuid,uuid,boolean,text) TO gt_owner;

-- The actual enforcement: an attendant can no longer insert a write_off
-- movement directly at all -- only through sp_request_writeoff above.
DROP POLICY IF EXISTS att_write_movement ON stock_movement;
CREATE POLICY att_write_movement ON stock_movement FOR INSERT TO gt_attendant
  WITH CHECK (staff_id = current_staff() AND reason = 'sale');

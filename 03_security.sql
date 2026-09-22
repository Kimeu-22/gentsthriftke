-- ============================================================================
-- GentsThriftKe — permissions
--
-- The point of this file: an attendant who gets hold of the API token, the
-- connection string, or a psql prompt still cannot see what the shop pays for
-- its stock, cannot change a price, and cannot make a sale disappear.
--
-- Hiding a button in the UI is a suggestion. This is the rule.
--
-- The API connects as gt_app and, on every request, does:
--     SET LOCAL app.staff_id  = '<uuid>';
--     SET LOCAL ROLE gt_attendant;   -- or gt_owner
-- SET LOCAL is transaction-scoped, so a pooled connection cannot leak one
-- person's role into the next person's query.
-- ============================================================================

BEGIN;

-- Roles in PostgreSQL are cluster-wide, not per-database, so a plain CREATE ROLE
-- fails the moment a second database on the same server runs this file -- a
-- staging copy alongside production, or a re-run after a schema reset. Create
-- only what is missing.
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['gt_owner','gt_attendant','gt_app'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('CREATE ROLE %I NOLOGIN', r);
    END IF;
  END LOOP;
END $$;
-- gt_app is the API's own role: it owns nothing and inherits only what these
-- two memberships give it, one transaction at a time.
GRANT gt_owner, gt_attendant TO gt_app;

-- Nobody gets anything by default.
REVOKE ALL ON ALL TABLES    IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;
-- USAGE on the schema is what lets a role even resolve an unqualified name (a function
-- call, a regprocedure cast) here at all -- it is checked before, and separately from,
-- any EXECUTE/SELECT grant on the object itself. gt_app calls SECURITY DEFINER functions
-- directly (fn_authenticate_staff, sp_record_sale for cost) before any SET LOCAL ROLE, so
-- it needs this itself: 05_multi_tenant.sql makes gt_app NOINHERIT, which stops it from
-- picking this up merely by being a member of gt_owner/gt_attendant.
GRANT USAGE ON SCHEMA public TO gt_owner, gt_attendant, gt_app;

-- ---------------------------------------------------------------- owner
-- The owner sees everything, but still cannot DELETE: the append-only triggers
-- in 02_logic.sql apply to every role, including this one.

GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO gt_owner;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO gt_owner;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO gt_owner;
REVOKE INSERT, UPDATE ON audit_log FROM gt_owner;   -- readable, never writable by hand
GRANT SELECT ON audit_log TO gt_owner;

-- ---------------------------------------------------------------- attendant

-- Catalogue: name, category, price, how many left.  Cost is not in the list.
GRANT SELECT ON v_catalogue_public TO gt_attendant;
GRANT SELECT (id, sku, name, category, sell_price, reorder_level, active)
  ON product TO gt_attendant;
-- No UPDATE on product at all: an attendant cannot quietly mark a 2,000/= jacket
-- down to 900/= for a friend.  Price changes are the owner's, and logged.

-- Selling.
GRANT SELECT, INSERT ON sale       TO gt_attendant;
GRANT SELECT, INSERT ON sale_line  TO gt_attendant;
GRANT SELECT, INSERT ON payment    TO gt_attendant;
GRANT USAGE, SELECT ON SEQUENCE sale_line_id_seq, payment_id_seq TO gt_attendant;
GRANT EXECUTE ON FUNCTION sp_record_sale(uuid,uuid,jsonb,jsonb,text,text,timestamptz,text)
  TO gt_attendant;
-- sp_void_sale is deliberately NOT granted.

-- Stock: may read quantities and record what leaves, may not price a delivery.
GRANT SELECT (id, client_uuid, product_id, qty_delta, reason, sale_id, staff_id,
              occurred_at, note)
  ON stock_movement TO gt_attendant;             -- unit_cost withheld
GRANT INSERT ON stock_movement TO gt_attendant;
GRANT USAGE, SELECT ON SEQUENCE stock_movement_id_seq TO gt_attendant;
GRANT EXECUTE ON FUNCTION fn_on_hand(uuid, timestamptz) TO gt_attendant;
-- fn_avg_cost is NOT granted.  sp_record_sale is SECURITY DEFINER below so it
-- can still snapshot cost on the attendant's behalf without exposing it.

-- Shifts: own shift only, enforced by RLS below.
GRANT SELECT, INSERT, UPDATE ON shift TO gt_attendant;
GRANT SELECT ON staff TO gt_attendant;

-- Explicitly out of reach.
REVOKE ALL ON bill, price_change, audit_log FROM gt_attendant;
REVOKE ALL ON v_month_pnl, v_shrinkage, v_product_velocity, v_stock_on_hand
  FROM gt_attendant;

-- sp_record_sale must read cost and write stock as a privileged operation,
-- while the caller stays unable to read cost directly.
ALTER FUNCTION sp_record_sale(uuid,uuid,jsonb,jsonb,text,text,timestamptz,text)
  SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION sp_void_sale(uuid,uuid,text)
  SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION sp_receive_stock(uuid,uuid,integer,numeric,uuid,timestamptz,text)
  SECURITY DEFINER SET search_path = public, pg_temp;
REVOKE EXECUTE ON FUNCTION sp_void_sale(uuid,uuid,text) FROM PUBLIC, gt_attendant;
REVOKE EXECUTE ON FUNCTION sp_receive_stock(uuid,uuid,integer,numeric,uuid,timestamptz,text)
  FROM PUBLIC, gt_attendant;
GRANT EXECUTE ON FUNCTION sp_void_sale(uuid,uuid,text) TO gt_owner;
GRANT EXECUTE ON FUNCTION sp_receive_stock(uuid,uuid,integer,numeric,uuid,timestamptz,text)
  TO gt_owner;

-- ---------------------------------------------------------------- row-level

-- The audit log must be writable by the triggers and by nobody else.  Left as
-- INVOKER, trg_audit runs with the caller's rights, so the owner's own UPDATE
-- fails with "permission denied for table audit_log" -- and the only ways out
-- would be to grant everyone INSERT on the audit trail (making it forgeable) or
-- to drop the audit trigger.  SECURITY DEFINER gives the trigger its own rights
-- while every human role keeps SELECT at most: the log records you, and you
-- cannot write to it.
ALTER FUNCTION trg_audit()     SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION trg_log_price() SECURITY DEFINER SET search_path = public, pg_temp;
REVOKE ALL ON FUNCTION trg_audit(), trg_log_price() FROM PUBLIC;

ALTER TABLE sale           ENABLE ROW LEVEL SECURITY;
ALTER TABLE payment        ENABLE ROW LEVEL SECURITY;
ALTER TABLE shift          ENABLE ROW LEVEL SECURITY;
ALTER TABLE stock_movement ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION current_staff() RETURNS uuid
LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('app.staff_id', true), '')::uuid;
$$;
GRANT EXECUTE ON FUNCTION current_staff() TO gt_owner, gt_attendant;

-- Owner: unrestricted.
CREATE POLICY owner_all_sale     ON sale           FOR ALL TO gt_owner USING (true) WITH CHECK (true);
CREATE POLICY owner_all_payment  ON payment        FOR ALL TO gt_owner USING (true) WITH CHECK (true);
CREATE POLICY owner_all_shift    ON shift          FOR ALL TO gt_owner USING (true) WITH CHECK (true);
CREATE POLICY owner_all_movement ON stock_movement FOR ALL TO gt_owner USING (true) WITH CHECK (true);

-- Attendant: reads only today's sales, writes only under their own name.
-- Yesterday's takings are none of their business, and a sale cannot be
-- back-dated into a shift that has already been reconciled.
CREATE POLICY att_read_own_sales ON sale FOR SELECT TO gt_attendant
  USING (staff_id = current_staff() AND occurred_at >= date_trunc('day', now()));
CREATE POLICY att_write_sales ON sale FOR INSERT TO gt_attendant
  WITH CHECK (staff_id = current_staff()
              AND occurred_at >= date_trunc('day', now()) - interval '1 hour'
              AND status = 'complete');

CREATE POLICY att_read_own_pay ON payment FOR SELECT TO gt_attendant
  USING (staff_id = current_staff() AND received_at >= date_trunc('day', now()));
CREATE POLICY att_write_pay ON payment FOR INSERT TO gt_attendant
  WITH CHECK (staff_id = current_staff());

CREATE POLICY att_own_shift ON shift FOR SELECT TO gt_attendant
  USING (staff_id = current_staff());
CREATE POLICY att_open_shift ON shift FOR INSERT TO gt_attendant
  WITH CHECK (staff_id = current_staff());
-- Closing a shift is a one-way door: you may fill in the count once, and you
-- may not reopen it afterwards to adjust the number.
CREATE POLICY att_close_shift ON shift FOR UPDATE TO gt_attendant
  USING (staff_id = current_staff() AND closed_at IS NULL)
  WITH CHECK (staff_id = current_staff() AND closed_at IS NOT NULL);

CREATE POLICY att_read_movement ON stock_movement FOR SELECT TO gt_attendant
  USING (true);
CREATE POLICY att_write_movement ON stock_movement FOR INSERT TO gt_attendant
  WITH CHECK (staff_id = current_staff() AND reason IN ('sale','write_off'));
-- 'delivery' is absent on purpose: an attendant cannot invent stock arriving,
-- which would otherwise let them cover a shortfall by inventing a delivery
-- and selling the phantom pieces.

COMMIT;

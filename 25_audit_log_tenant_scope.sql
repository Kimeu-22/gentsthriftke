-- ============================================================================
-- GentsThriftKe -- close GT-SEC-003: audit_log gets a shop_id and RLS.
--
-- audit_log is a full-row before/after JSONB snapshot of every audited table's
-- changes -- customer names/phones, staff phones, price changes -- across every
-- shop, and gt_owner already has SELECT on it. No route queries it today (grep
-- confirms), so this is not exploitable through the app yet, but the moment
-- someone adds "show the owner an activity log" (a very natural feature) and
-- writes SELECT * FROM audit_log ... without separately remembering to filter
-- by shop, every shop's history becomes visible to every owner. See
-- security/reports/2026-09-28-audit.md (GT-SEC-003) for the full writeup.
--
-- Only five tables are ever audited (see the audit_* triggers in 02_logic.sql):
-- sale, product, bill, staff, stock_movement. All five already carry shop_id
-- directly, so trg_audit() can pull it from NEW/OLD the same way it already
-- pulls id -- no per-table special-casing needed, now or for any future
-- audited table, as long as it too carries shop_id (every business table does).
--
-- Safe to enable plain RLS here (no FORCE): trg_audit() is already SECURITY
-- DEFINER (03_security.sql), so it runs as the table owner and bypasses RLS
-- for its own inserts regardless. FORCE ROW LEVEL SECURITY is a separate,
-- bigger question the report deliberately does not bundle into this fix --
-- it would require checking every SECURITY DEFINER function re-implements
-- what its target table's policies claim (the GT-SEC-002 lesson).
--
-- Existing rows are backfilled by joining back to each row's own table, one
-- UPDATE per audited table (only five, explicit beats dynamic SQL here). A
-- row whose original record has since been deleted stays shop_id IS NULL --
-- the safe failure mode: invisible to every owner, never guessed at.
-- ============================================================================
BEGIN;

ALTER TABLE audit_log ADD COLUMN IF NOT EXISTS shop_id uuid;

UPDATE audit_log a SET shop_id = t.shop_id FROM sale t           WHERE a.table_name = 'sale'           AND a.row_id = t.id::text AND a.shop_id IS NULL;
UPDATE audit_log a SET shop_id = t.shop_id FROM product t        WHERE a.table_name = 'product'        AND a.row_id = t.id::text AND a.shop_id IS NULL;
UPDATE audit_log a SET shop_id = t.shop_id FROM bill t           WHERE a.table_name = 'bill'           AND a.row_id = t.id::text AND a.shop_id IS NULL;
UPDATE audit_log a SET shop_id = t.shop_id FROM staff t          WHERE a.table_name = 'staff'          AND a.row_id = t.id::text AND a.shop_id IS NULL;
UPDATE audit_log a SET shop_id = t.shop_id FROM stock_movement t WHERE a.table_name = 'stock_movement' AND a.row_id = t.id::text AND a.shop_id IS NULL;

CREATE OR REPLACE FUNCTION trg_audit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_actor uuid; v_shop uuid;
BEGIN
  v_actor := NULLIF(current_setting('app.staff_id', true), '')::uuid;
  v_shop  := COALESCE((to_jsonb(NEW)->>'shop_id'), (to_jsonb(OLD)->>'shop_id'))::uuid;
  INSERT INTO audit_log (table_name, row_id, action, actor, before, after, shop_id)
  VALUES (TG_TABLE_NAME,
          COALESCE((to_jsonb(NEW)->>'id'), (to_jsonb(OLD)->>'id')),
          TG_OP, v_actor,
          CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
          CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END,
          v_shop);
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION trg_audit() FROM PUBLIC;

ALTER TABLE audit_log ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS owner_read_own_audit_log ON audit_log;
CREATE POLICY owner_read_own_audit_log ON audit_log FOR SELECT TO gt_owner
  USING (shop_id = current_shop());

COMMIT;

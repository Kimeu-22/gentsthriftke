-- ============================================================================
-- GentsThriftKe — owner can edit and delete attendants
--
-- Editing already works through owner_manage_attendants (03/05): that policy
-- covers any column change on an attendant row in the owner's own shop,
-- including name/phone, not just pin_hash.
--
-- Deleting is new: no role has ever had DELETE on any table (matching the
-- "nothing is erased" ledger philosophy), but staff is not a ledger. An
-- attendant who never made a sale should be removable outright; one who has
-- sale/shift/stock_movement history is protected anyway, for free, by the
-- existing foreign keys (RESTRICT) pointing at staff.id — the delete simply
-- fails with a clear error instead of orphaning history.
-- ============================================================================

BEGIN;

GRANT DELETE ON staff TO gt_owner;

DROP POLICY IF EXISTS owner_delete_attendant ON staff;
CREATE POLICY owner_delete_attendant ON staff FOR DELETE TO gt_owner
  USING (shop_id = current_shop() AND role = 'attendant');

COMMIT;

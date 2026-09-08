-- ============================================================================
-- GentsThriftKe — self-service profile updates
--
-- self_update_staff (05) already lets either role UPDATE their own staff row
-- (id = current_staff()); it was only ever exercised for pin_hash. Extending
-- it to name/phone so an owner or attendant can fix their own contact details
-- (new SIM, name change) without needing shell access to the database.
-- ============================================================================

BEGIN;

GRANT UPDATE (name, phone) ON staff TO gt_attendant;

COMMIT;

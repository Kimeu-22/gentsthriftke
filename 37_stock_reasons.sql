-- 37_stock_reasons.sql
-- Two new stock movement reasons, for moving stock between branches. Nothing uses them yet: the rules
-- and the transfer function come in later steps. Safe to re-run.
--
-- This file is on its own because PostgreSQL cannot use a new enum value in the transaction that adds
-- it. It has no BEGIN/COMMIT on purpose. It changes the list of allowed values, not any table, so it
-- needs none of the table-locking that 35_ and 36_ do.
ALTER TYPE movement_reason ADD VALUE IF NOT EXISTS 'transfer_out';
ALTER TYPE movement_reason ADD VALUE IF NOT EXISTS 'transfer_in';

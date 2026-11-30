-- Undoes 37_stock_reasons.sql as far as that is possible. It lives in rollback/ so migrate.mjs never
-- picks it up.
--
-- PostgreSQL cannot remove a value from an enum type. The two values STAY. Unused, they do nothing.
-- (Removing them would mean rebuilding the type and rewriting stock_movement, which is not worth it.)
--
-- All this does is remove the history row, so that taking file 37 out of the code does not make
-- db-update.ps1 stop because the database "has files your code does not have". Applying 37_ again is
-- harmless. Roll back any later migration that uses the values first.
BEGIN;
DELETE FROM public.schema_migrations WHERE filename = '37_stock_reasons.sql';
COMMIT;

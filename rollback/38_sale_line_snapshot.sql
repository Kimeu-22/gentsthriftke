-- Undoes 38_sale_line_snapshot.sql. It lives in rollback/ so migrate.mjs never picks it up.
--
-- It stops new sale lines being filled, which is the only thing that can affect selling. It deliberately
-- KEEPS the columns and their values: they record what items were called when sold, and once a name
-- changes that cannot be worked out again from the catalogue. Unfilled, the columns are harmless.
--
-- It also removes the history row. Applying 38_ again puts the trigger back and fills the lines saved
-- in the meantime with the names of that day.
BEGIN;
SET LOCAL lock_timeout = '5s';
DROP TRIGGER IF EXISTS snapshot ON sale_line;
DROP FUNCTION IF EXISTS trg_sale_line_snapshot();
DELETE FROM public.schema_migrations WHERE filename = '38_sale_line_snapshot.sql';
COMMIT;

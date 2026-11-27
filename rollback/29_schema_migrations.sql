-- Undoes 29_schema_migrations.sql. It lives in rollback/ so migrate.mjs never picks it up.
-- Revert the migrate.mjs change as well: the new runner refuses a database that has tables but no history.

DROP TABLE IF EXISTS schema_migrations;

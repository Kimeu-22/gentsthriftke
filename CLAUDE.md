# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

GentsThriftKe: a phone-first stock/sales system for a Nairobi men's clothing shop (and, since the multi-tenant migration, any number of shops). Fastify API + a single-file offline-capable phone UI + PostgreSQL doing the actual enforcement. This repo (`backend/`) is the git root — there is no separate frontend repo or build step.

Live deployment: Render.com (auto-deploys on push to `main`) backed by Neon Postgres. See `README.dev.md` for where the database actually lives and how to reach it.

## Commands

```powershell
npm install                 # install deps
npm run dev                 # start with --watch, reads .env
npm run start                # start once, reads .env
node migrate.mjs --reset     # drop and recreate schema + gt_app role (run after editing any 0N_*.sql file)
node migrate.mjs             # apply only the migration files this database has not had
node migrate.mjs --baseline-through=28   # once per database older than the history table; see README.dev.md
npm run test:api             # pwsh ./test-api.ps1 — destructive smoke suite, see warning below
npm run import:excel -- --file <path> --shop <shop-id> [--apply]   # reconcile a shop's spreadsheet into the DB
```

There is no unit test framework — correctness is verified by `test-api.ps1` (HTTP-level smoke tests against a running server) and `99_test.sql` (`npm run db:test`, exercises the SQL security model directly via psql). Both are all-or-nothing suites; there's no "run a single test" mode.

**`test-api.ps1` is destructive** — it signs in as the seeded owner/attendant, records real sales, changes a real price, and delivers real stock. Never run it against a database with real shop data (this has happened before; see `README.dev.md`). It's safe to run against Neon only when pointed at a throwaway/dev database, or via CI where it runs against a disposable `postgres:18` service container.

## Branch workflow

Feature branch off `main` → push → open PR → wait for CI (`.github/workflows/ci.yml`) to go green → merge. Never commit straight to `main`. This Claude Code environment cannot complete GitHub's interactive auth, so pushing and merging are done by the user, not by Claude.

## Architecture

**The one idea that matters**: the API holds no permissions of its own. It connects to Postgres as `gt_app`, a role that owns nothing. On every request it opens a transaction, does `SET LOCAL app.staff_id = <caller>` and `SET LOCAL ROLE gt_owner|gt_attendant`, then runs the query and commits. `SET LOCAL` is transaction-scoped, so a pooled connection can never leak one person's privileges into the next request. Anything an attendant shouldn't be able to do is refused by Postgres itself (RLS policies, column grants, `SECURITY DEFINER` functions), not by an `if` in `server.js`. See the helper `asStaff()` near the top of `server.js` and the comment above it.

**`gt_app` must hold no rights of its own** from `gt_owner` or `gt_attendant`. From PostgreSQL 16 each membership keeps its own inherit setting, so `ALTER ROLE gt_app NOINHERIT` (in `05_`) did not fix memberships already granted by `03_`; `34_login_role_no_inherit.sql` does. Grant any new membership to `gt_app` `WITH INHERIT FALSE` (inside a version check if the file must also run on PostgreSQL 15). A new `SECURITY DEFINER` function is open to everyone, `gt_app` included, until you `REVOKE ALL ... FROM PUBLIC`; `99_test_login_role.sql` fails on an unexpected one. CI runs on the same PostgreSQL major version as production (18) because 15 cannot show the inherit fault.

**Multi-tenancy**: every business table carries a `shop_id`, auto-filled on insert by a `trg_set_shop_id` trigger that reads `current_shop()` (a `SECURITY DEFINER` function, needed because it queries `staff`, which itself has RLS — without `SECURITY DEFINER` this recurses). Views and `SECURITY DEFINER` stored procedures (`sp_record_sale`, `sp_void_sale`, `sp_receive_stock`, `fn_authenticate_staff`) bypass RLS by default because they're owned by the table owner — every one of them has an explicit `shop_id = current_shop()` filter or check hand-written into it. If you add a new view or `SECURITY DEFINER` function, it needs the same explicit filter; RLS alone will not protect it. For a new shop table, call `fn_apply_shop_rls('<table>')` (from `30_catalogue_reference.sql`; its flags choose who may write and whether attendants read), and make every link to another shop table a composite foreign key on `(shop_id, id)` so a row can never point at another shop's row.

**Variants** (`32_variants.sql`): a product is what is browsed; a variant (such as M / Navy) is what will be stocked and sold. A variant has exactly one value for each option its product uses, no two active variants of a product are identical, and a variant never moves to another product. These rules are checked at commit; `fn_check_variant` locks the product row first so two overlapping saves take turns. Keep that lock if you replace the function. The barcode column and `fn_find_variant_by_code` exist but the barcode feature is on hold.

**Temporary rules from `33_backfill_catalogue.sql`**, so the app can keep writing to `product` until it is switched to variants: a new product gets a default variant (`product_default_variant`), edits to its price, reorder level, SKU or on/off setting are copied to its only variant (`product_sync_variant`), and the typed `category` is linked to a `category` row (`product_link_category`). All three must be dropped by the step that switches the app, and `product_link_category` reads `product.category`, so it must go before that column does. `product_needs_variant` (no product without a variant) is permanent. A SQL suite that builds its own sized products switches these rules off inside its rolled-back transaction.

**Branches** (`35_locations.sql`): a shop is the paying tenant; a `location` is a place inside it. Every shop always has one open default branch. The app does not send a branch or a variant yet, so `fill_location` and `fill_variant` triggers supply them: stock moved by a sale or its void goes to the sale's branch; anything else to the person's home branch if it is open, else the default. A product with more than one variant must name it (a void copies it from the sale line). Code that picks a branch itself must follow the same rules, and a closed home branch must fall back to the default rather than refuse the sale.

**Migrations that alter busy tables** (`staff`, `sale`, `sale_line`, `shift`, `stock_movement` and so on) must take all their table locks first, with the short-wait retry block at the top of `35_locations.sql`. Locking them one statement at a time deadlocked with sales in progress in local testing. A migration that only updates existing rows still needs the block, in `EXCLUSIVE` mode (see `36_backfill_variant_location.sql`): that still allows reads but stops the app locking rows, and without it a void halfway through deadlocked the update.

**Since `36_backfill_variant_location.sql`** every sale, shift, cash-out and stock movement has a branch, and every sale line, stock movement and write-off request has a variant. Keep it that way; `99_test_backfill_locations.sql` checks it.

**Stock moves between branches** (`37_stock_reasons.sql`) use the reasons `transfer_out` and `transfer_in`. Nothing creates them yet. Before anything does: `v_stock_on_hand.total_received`, and so `sell_through_pct`, counts every stock increase, which would include `transfer_in` and already includes `sale_void`; and the report screen has no label (`REASON_TEXT` in `gentsthrift.html`) for the two new reasons. A new enum value needs its own migration file with no other statement using it.

**A sale line keeps what was sold** (`38_sale_line_snapshot.sql`): `product_name`, `variant_label`, `sku`, `barcode`, `brand_name`, `category_name`, `size_label`, `colour_label`, filled by the `snapshot` trigger on insert. Anything that shows or reports a past sale should read these, not the live product row. Lines older than that file hold the names of the day it ran. The trigger reads `product.category` when a product has no linked category, so replace it before that column is dropped.

**Data model**: append-only ledger (`stock_movement`) rather than a mutable `on_hand` counter; sales are immutable once recorded and can only be reversed via `sp_void_sale`, never edited or deleted; costing is weighted-average via `fn_avg_cost`. Shift cash reconciliation shows variance to owners only, never to the attendant who closed the shift.

**SQL migration files run in numeric order** (`01_schema.sql` ... `19_sale_discount.sql`), applied by `migrate.mjs`. `01`–`04` are the original verified core (schema, business logic/procedures, RLS/security, seed data) — treat these as load-bearing and don't casually rewrite them. `05` onward are the multi-tenant migration layered on top. `99_test.sql` is a separate psql-only acceptance script, not part of the migration chain. `17_report_paywall.sql` replaces `fn_report` from `15_reports.sql` (adds the KES 100 day-pass gate for quarter/half-year/year reports), so never re-run `15_` after `17_` on a live database. Paid-report payments are approved by the app operator with `node --env-file=.env operator-reports.mjs list|approve|reject` (admin connection only); the same approvals can be done from a phone at `/operator` (`operator.html`), signed in with one long operator key set by `operator-reports.mjs set-key --apply` (only its bcrypt hash is stored; the API calls two key-checked SECURITY DEFINER functions and still never holds the admin URL); `REPORT_PAY_TO` (free text, environment variable on the server). Discounts: `sale.discount` (+ `discount_reason`) is money the customer was not charged, never a payment or a debt; `19_sale_discount.sql` replaces `v_sale_totals`, `fn_day_core`, `fn_report_head`, `fn_report_core` and `sp_record_sale` (now 10 arguments) with copies that subtract it, so never re-run `06_`, `14_` or `15_` after `19_` on a live database (since `29_schema_migrations.sql`, `migrate.mjs` records what has run, never runs a file twice, and refuses an older file that is missing from the history; this does not protect a file pasted in by hand). Any new SQL that adds up `qty * unit_price` for a sale must subtract `sale.discount` is what owners are told when they are asked to pay. When adding a new migration file, follow the `NN_description.sql` naming so `migrate.mjs`'s `isMigrationSql()` picks it up, and restate `SECURITY DEFINER SET search_path = public, pg_temp` explicitly on any function you `CREATE OR REPLACE` there (Postgres does not reliably preserve it otherwise across a replace).

**`server.js`** is a single file: static routes for `/` (serves `gentsthrift.html`) and `/sync.js` (serves `public/sync.js`) so the phone UI and API share an origin (no CORS), then the route handlers, each wrapped in `asStaff()`. `toHttp()` maps Postgres error codes (`P0001`, `23505`, `23503`, `23514`, `42501`, ...) to HTTP statuses so a rule Postgres refuses surfaces as a real error message instead of a generic 500. `/debug/reset-owner` only exists when `DEBUG_SECRET` is set and only accepts localhost — must stay disabled in any real deployment.

**Frontend (`gentsthrift.html` + `public/sync.js`)** is offline-first: `SyncClient` in `sync.js` keeps the catalogue and session in IndexedDB, queues operations (sales, stock movements, staff changes) in a durable outbox keyed by `client_uuid` for idempotent replay, and retries with backoff when connectivity returns. `gentsthrift.html` is intentionally a single file with inline `<style>`/`<script type="module">` — there's no bundler, so don't introduce one for a small change; add markup/CSS/JS directly in place, following the existing CSS-custom-property token pattern (`--ink`, `--green`, etc., themed for light/dark under `:root` / `@media (prefers-color-scheme: dark)` / `:root[data-theme="dark"]`).

**HTTPS in local dev** is optional: `server.js` runs plain HTTP if `SSL_PFX_PATH`/`SSL_PFX_PASS` (or `SSL_KEY_PATH`/`SSL_CERT_PATH`) aren't set. When HTTPS is on, the public HTTPS port is `PORT` and there's an internal HTTP fallback on `HTTP_INTERNAL_PORT` (default `30001`) — useful when a client can't negotiate the self-signed dev cert.

## Guardrails (from prior project history — still binding)

- Don't replace the raw SQL model with an ORM; don't make the stock ledger anything but append-only; don't make sales mutable.
- Don't expose cost prices or shift-variance figures to attendants — those are owner-only by design, enforced at the DB layer.
- Don't add permissive CORS — same-origin serving is why there is none today.
- Don't store credentials or connection strings in frontend code, commits, or chat; `DATABASE_URL` (`gt_app`, restricted) and `ADMIN_DATABASE_URL` (owner, DDL/import-excel only) are both real secrets and `server.js` must never use the admin one.
- Before any destructive database change (reset, bulk update against Neon), ask first — Neon holds real shop data, not just dev fixtures.

## UAT / demo environment

A separate UAT copy (sales demos, onboarding, training) runs this same code with `APP_ENV=uat` on its own Render service and its **own Neon project**. See `UAT.md`. Rules for changes:
- Anything UAT-only goes behind `ENV.isUat` (`lib/environment.js`); with `APP_ENV` unset, production must behave byte-for-byte as before.
- The UAT database is built only by `uat/build-db.mjs` (real `migrate.mjs` + migrations minus `04_seed.sql`, then `uat/sql/uat_marker.sql` and `uat/sql/demo_seed.sql`). New migrations therefore reach UAT on the next `npm run uat:db:reset`; if a migration changes a procedure the demo seed calls, update `uat/sql/demo_seed.sql` in the same PR (CI's `uat` job will fail otherwise).
- UAT tools read `UAT_ADMIN_DATABASE_URL` only, never `ADMIN_DATABASE_URL`. Never weaken the safety checks in `lib/environment.js` / `uat/build-db.mjs`.

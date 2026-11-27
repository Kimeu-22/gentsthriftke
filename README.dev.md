# Development (Windows)

Quick steps to get the backend running for local development on Windows.

Prereqs:
- Node 20.6+
- psql (Postgres client) or Docker

1) Install dependencies

```powershell
cd backend
npm install
```

2) Copy the example env

```powershell
Copy-Item .env.example .env
```

3) (Optional) generate and trust a dev PFX for HTTPS

```powershell
pwsh scripts/generate-dev-cert.ps1
pwsh scripts/install-dev-cert.ps1 -PfxPath certs/server.pfx -PfxPass devpass
```

4) Run migrations (this will reset when `--reset` is passed)

```powershell
node migrate.mjs --reset
```

Without `--reset`, only the files this database has not had are applied. The table `schema_migrations` records them, and an ordinary run leaves the `gt_app` password as it is.

**A database that existed before `29_schema_migrations.sql`** has no history, so the runner refuses it. Record its history once:

```powershell
psql "$env:ADMIN_DATABASE_URL" -f check_migrations.sql   # read-only: every row up to your last file must be t
node migrate.mjs --baseline-through=28                   # records files up to 28, runs none of them
node migrate.mjs                                         # applies 29 and anything newer
```

Use the number of the last file the check shows as present. The baseline is refused if the database does not match it. To undo a migration, see the matching file in `rollback/`.

5) Start the server

```powershell
npm run start
```

6) Run smoke tests

```powershell
pwsh ./test-api.ps1 -Api 'https://localhost:3000'
# or if TLS problematic
pwsh ./test-api.ps1 -Api 'http://127.0.0.1:30001'
```

Notes:
- Do not commit `.env` or `certs/*.pfx`.
- If your cloud DB blocks connections, run Postgres locally via Docker and point `DATABASE_URL` to it.
- **`test-api.ps1` is not read-only.** It signs in as the seeded owner/attendant, records real sales, changes a real price, and delivers real stock. Only run it against a throwaway/dev database — never against a shop with real inventory or sales in it. (If you do run it by accident: the sales it creates can be reversed with `sp_void_sale`, and `import-excel.mjs` below will put stock counts and prices back to what the spreadsheet says.)

## Where the database actually lives

There is no local database file — it's a hosted Postgres database on [Neon](https://neon.tech). Two connection strings matter, both in `.env`:

- `DATABASE_URL` — the restricted `gt_app` role. This is what `server.js` uses. It can only do what a logged-in owner/attendant is allowed to do.
- `ADMIN_DATABASE_URL` — the database owner. Required for anything DDL (the `0N_*.sql` files) and for `import-excel.mjs`, which writes rows directly with an explicit `shop_id` rather than through a logged-in session. `server.js` never uses this one.

To look at or edit data directly (not through the app), either:
- **psql** (already on this machine): `psql "$env:ADMIN_DATABASE_URL" -c "SELECT * FROM product WHERE shop_id = '<shop-id>';"`
- **Neon's web console** (console.neon.tech, if you have login access to the project) — has a table browser and SQL editor, no terminal needed.

The `01_schema.sql` through `10_*.sql` files are the database's structure (tables, permissions, functions) — edit those only to change how the system works, not to change any shop's actual data.

## Importing an updated shop inventory spreadsheet

`import-excel.mjs` reads a GentsThriftKe-style workbook (Inventory + Bills sheets) and reconciles it into the database: corrects stock counts and prices to match the sheet, adds genuinely new products, and imports unpaid bills. It never replays historical sales — see the comment at the top of the file for why.

It's always a dry run unless you pass `--apply`, and it's safe to re-run (running it twice never double-counts stock).

```powershell
# 1. Preview what would change — nothing is written yet
npm run import:excel -- --file "C:\path\to\Updated Inventory.xlsx" --shop <shop-id>

# 2. Read the "Changes" list it prints. If it looks right:
npm run import:excel -- --file "C:\path\to\Updated Inventory.xlsx" --shop <shop-id> --apply
```

Find `<shop-id>` with `psql "$env:ADMIN_DATABASE_URL" -c "SELECT id, name FROM shop;"`. GentsThriftKe's own shop id is `7023b38f-caad-42c3-9ef6-d6ea970f5240`.

Onboarding a brand-new shop from its own spreadsheet in one step:

```powershell
npm run import:excel -- --file "C:\path\to\Their Inventory.xlsx" `
  --new-shop "Their Shop Name" --owner-name "Owner Name" `
  --owner-phone "2547..." --owner-pin "1234" --apply
```

## Backfilling sales made in Excel before a shop switched to the app

If a shop kept using its spreadsheet's "Sales Entry" tab for a while after `import-excel.mjs` had already reconciled its stock counts, those sales exist in the spreadsheet but never became `sale` records — the dashboard won't show that revenue/profit even though the stock counts already reflect it (since Inventory's "Qty In Stock" is itself calculated from Sales Entry).

`backfill-sales-entry.mjs` records those sales (with real per-item costs and any genuine partial payments, so debtors show up correctly) **without touching stock** — the reconciliation already accounted for it. Give it a `--since` date matching whenever `import-excel.mjs` was last run for that shop, so it only picks up sales after that point:

```powershell
# Preview first
npm run backfill:sales-entry -- --file "C:\path\to\Updated Inventory.xlsx" --shop <shop-id> --since 2026-09-01

# Then commit
npm run backfill:sales-entry -- --file "C:\path\to\Updated Inventory.xlsx" --shop <shop-id> --since 2026-09-01 --apply
```

Safe to re-run — an order already backfilled (matched by shop + date + customer) is skipped, not duplicated.

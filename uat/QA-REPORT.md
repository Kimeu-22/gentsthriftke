# GentsThriftKe UAT: QA report

**Scope:** the UAT environment in branch `feature/uat-environment`, plus a review of the current code (`main` as of the uploaded snapshot).
**Date:** 22 Sep 2026. **Tested on:** Node 22, PostgreSQL 16, Chromium (Playwright), PowerShell 7.4.
**Setup:** two separate local Postgres servers. Port 5432 stood in for **production**, with the original seed data and test activity. Port 5433 was the **UAT** server.

## 1. Summary

| Area | Result |
|---|---|
| Regression: CI SQL suites (dayclose, reports, logo, paywall, operator, discount) | 549 / 549 pass, before and after the change |
| Regression: API suite `test-api.ps1`, production mode | 214 / 214 pass, before and after |
| Production-mode output unchanged | `/`, `/operator` byte-identical to the files; `/health` body unchanged; no new headers; `/robots.txt` still 404 |
| "Production" database untouched by every UAT action | row counts and role-password hashes identical before and after all UAT builds, rebuilds and tests |
| UAT acceptance suite (`uat/smoke-test.mjs`) | 101 / 101 pass (also after a live rebuild) |
| UAT browser checks | 19 / 19 pass |
| UAT safety locks (section 3) | 18 / 18 behave as designed |
| CI `uat` job, run locally step by step | pass |
| Defects found | 15 (2 high, 3 medium, 9 low, 1 question for you). 1 fixed (GT-UAT-002); the rest are logged below |

## 2. What was tested

**Functional / integration (UAT suite):** shift open (and refusing a second), cash sale through `/sync`, idempotent replay (same `client_uuid` gives the same sale), stock ledger arithmetic, overselling refused with a reason, a mixed batch where one bad op doesn't block the others, day summary and day sales list, void (needs a reason; owner only; with a cash refund; not twice), dashboard (history, debtors, unpaid bills), shift report, free reports (day/week/month), year report locked with "DEMO ONLY" pay text, a second pass request refused, operator list / approve / report unlocked, a wrong operator key refused.

**CRUD (Sandbox shop):** product with opening stock, duplicate name refused, price change, delivery, write-off, stock 5 + 3 − 1 = 7, deactivate; attendant add / duplicate phone refused / sign-in / PIN reset / rename / delete; bill add / pay / pay twice refused; shop settings read and write; logo upload / SVG refused / remove.

**Authentication:** all demo sign-ins, wrong PIN, deactivated staff, missing fields, no token, forged token, lockout after repeated wrong PINs.

**Roles:** the attendant is refused (403) on dashboard, shift report, day summary, reports, team, settings, add product and add bill. The attendant catalogue has no cost prices; the owner's does.

**Tenant isolation:** each shop sees only its own products and staff; a cross-shop re-price gets 404; a cross-shop sale is refused.

**Validation:** impossible date, unknown report type, negative price, a PIN with letters, a wrong current PIN, bad phone, non-UUID ID, short M-Pesa code, closing a shift with no count, shop hours reversed, a sync batch over 200.

**Performance (local, indicative only):** catalogue p50 5 ms / p95 7 ms; dashboard p50 22 ms / p95 25 ms; 20 parallel reads in 80 ms; a 200-operation offline batch replayed in 250 ms. Expect Render free tier plus Neon to add network latency and 30 to 60 s cold starts. The suite's limit is 1,500 ms p95 (`UAT_P95_LIMIT_MS`).

**UI (Playwright, 390×844 phone and 1280 desktop, light and dark):** UAT strip visible, stays pinned while scrolling, and follows the dark theme; title labelled; three demo buttons fill the form; the owner reaches the dashboard; the attendant sees only Sell and Stock; the operator page is labelled; production mode shows no strip, no buttons and the original title; no script errors apart from GT-UAT-011; no horizontal scroll.

**Onboarding rehearsal:** the sample workbook dry-run and apply into UAT through the wrapper; the new owner signs in and sees the imported stock; duplicate and bad-price rows produce warnings.

## 3. Safety-lock tests

| # | Scenario | Expected | Result |
|---|---|---|---|
| B1 | build without `APP_ENV=uat` | refuse | ✅ |
| B2 | only the live `ADMIN_DATABASE_URL` / `DATABASE_URL` set | refuse (never read) | ✅ |
| B3 | `PROTECTED_DB_HOSTS` empty | refuse | ✅ |
| B4 | UAT URL on a protected host | refuse | ✅ |
| B5 | live DB via an **unlisted** hostname, with `--yes` | refuse (tables, no marker) | ✅ |
| B6 | same with `--init --yes` | refuse | ✅ |
| B7 | empty DB without `--init` | refuse | ✅ |
| B8 | `UAT_APP_DB_PASSWORD` too short | refuse | ✅ |
| B9 | another DB on the server uses `gt_app` | refuse | ✅ |
| S1 | correct UAT config | start | ✅ |
| S2 | UAT server → live DB, listed host | refuse | ✅ |
| S3 | UAT server → live DB, unlisted hostname | refuse (no marker) | ✅ |
| S4 | UAT server as DB owner, not `gt_app` | refuse | ✅ |
| S5 | `DEBUG_SECRET` / `ADMIN_DATABASE_URL` on the service | refuse | ✅ |
| S6 | `PROTECTED_DB_HOSTS` missing | refuse | ✅ |
| S7 | `APP_ENV=staging` (typo) | refuse | ✅ |
| S8 | another DB on the server uses `gt_app` | refuse | ✅ |
| T1 | UAT suite pointed at a production-mode server | refuse to run | ✅ |
| I1 | import wrapper → live DB via unlisted hostname | refuse | ✅ |

(S1 is the positive control, so 18 refusals plus 1 start.)

## 4. Defects

Severity: **High** = security or availability impact now; **Medium** = a rule the design promises is not enforced; **Low** = robustness, messages, cosmetics.
Every defect except GT-UAT-002 also exists on production today. None were changed here except GT-UAT-002, so production behaviour stays as you know it. Fix each one on a feature branch, prove it on UAT, then merge.

### GT-UAT-001 · High · Operator-key lockout can be bypassed by forging `X-Forwarded-For`
`server.js` uses `trustProxy: true`, so `req.ip` is whatever the client puts first in `X-Forwarded-For`. The operator-key throttle is keyed by `req.ip`, so an attacker can guess operator keys without ever being locked out. The same trust makes the `/debug/reset-owner` "localhost only" check spoofable whenever `DEBUG_SECRET` is set.
**Steps:**
1. Send 7 requests: `curl -H "x-operator-key: wrongwrong$i" -H "x-forwarded-for: 10.0.0.$i, 203.0.113.9" https://<host>/operator/reports`, with `$i` = 1…7.
2. Expected: 429 from the 6th. **Actual: 401 every time.**

**Fix available (opt-in):** `TRUST_PROXY=1`. In the same test UAT locks out on the 6th request. Confirm Render's hop count on UAT (section 8 of UAT.md), then set it on production.

### GT-UAT-002 · High · API crashes when the database closes an idle connection · **FIXED in this branch**
There was no `pool.on('error')` listener, so a server-side disconnect (Neon restart or maintenance, `pg_terminate_backend`) became an uncaught exception and killed the process. Render restarts it: users see a short outage, and queued phone sales wait.
**Steps:**
1. Start the server and make one request.
2. `SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'gt_app';`
3. `curl /health`. **Actual (old code): connection refused; the log shows `Unhandled 'error' event … terminating connection due to administrator command`.**

**Fix:** log and continue; the pool reconnects on the next request. Verified: old code goes down, new code answers.

### GT-UAT-003 · Medium · Deactivated staff keep working for up to 30 days
Deactivation only blocks new sign-ins. An existing token (valid 30 days) still reads the catalogue and records sales and write-offs. `current_shop()` and the RLS policies don't check `staff.active`.
**Steps:**
1. Sign in as an attendant and keep the token.
2. As owner: `PATCH /staff/:id/active {"active":false}`.
3. With the old token: `GET /catalogue` returns 200; `POST /sync` with a `write_off` returns `ok:true`.

**Suggested fix:** add `AND active` in `current_shop()` (a new migration), so every policy and procedure refuses inactive staff.

### GT-UAT-004 · Medium · Attendants can record write-offs through the API
The UI shows "Record stock movement" to owners only, but `03_security.sql` allows attendants to insert `write_off` movements, and `/sync` accepts them. An attendant could make a stock shortfall "disappear" as a write-off. It still shows up in the owner's shrinkage list, but it looks legitimate there.
**Steps:** as attendant, `POST /sync` `{"operations":[{"type":"write_off","client_uuid":"<uuid>","product_id":"<id>","qty":1}]}` returns `ok:true`.
**Decision needed:** is this intended (the handoff doc says write-offs are owner-only)? If not, narrow the attendant policy to `reason = 'sale'`.

### GT-UAT-005 · Medium (matters once you sell to other shops) · A suspended shop can still sign in
`fn_authenticate_staff` doesn't check `shop.active`, so setting a non-paying client's shop inactive doesn't lock them out.
**Steps:** `UPDATE shop SET active = false WHERE id = …;` then `POST /auth/login` as its owner returns 200 with a token.

### GT-UAT-006 · Low · One `null` in a sync batch fails the whole batch with 500
**Steps:** `POST /sync {"operations":[null]}` returns **500** `Cannot read properties of null (reading 'type')`. The design says one bad operation must not affect the others.

### GT-UAT-007 · Low · Non-numeric bill amount gives a generic 500
**Steps:** `POST /bills {"name":"Y","amount":"abc","due_date":"2026-10-01"}` returns **500** "Something went wrong". Expected: 400 with a plain message.

### GT-UAT-008 · Low · Raw database wording shown to users
A negative opening float, bill amount or payment returns messages like `new row for relation "shift" violates check constraint "shift_opening_float_check"`.
**Steps:** `POST /shifts/open {"opening_float":-50}`. Suggest checking these in `server.js`, as other routes already do.

### GT-UAT-009 · Low · Login throttle is per phone and in memory only
Five wrong PINs lock one phone for 15 minutes, but there is no per-address limit, and the counter resets on every restart or deploy. With 4-digit PINs, a patient attacker on one number gets about 480 guesses a day, more across restarts.
**Steps:** 6 wrong PINs on 6 different phones all return 401 (never 429).

### GT-UAT-010 · Low · No browser security headers
There is no `Content-Security-Policy` / `frame-ancestors`, `X-Frame-Options`, `X-Content-Type-Options` or `Referrer-Policy`, so the app can be framed by another site (clickjacking).
**Steps:** `curl -sI https://<host>/` shows none of these.

### GT-UAT-011 · Low · Missing favicon
Every page load logs a 404 for `/favicon.ico` in the browser console.

### GT-UAT-012 · Low (UI) · Money with cents overflows the dashboard tiles on phones
At 390 px wide, "Stock at cost KES 477,789.13" and "Capital stuck" are cut off at the tile edge.
**Steps:** sign in as the demo owner on a phone and open Dashboard. Suggest rounding tile figures to whole shillings, or letting them wrap or shrink.

### GT-UAT-013 · Low · The importer's dry run says "Created shop"
`import-excel.mjs --new-shop … ` without `--apply` prints `Created shop "…" (<id>)`, although nothing was written.

### GT-UAT-014 · Low (test debt) · `99_test.sql` is stale
It predates multi-tenancy: 20 checks FAIL and it aborts with `No shop context for this session`. It is not in CI, so it is easy to believe it passes. `test-api.ps1` also depends on `04_seed.sql`'s accounts.

### GT-UAT-015 · Info · Latent risks noted during review
- `product.sku` is unique across **all** shops (`product_sku_key`). Harmless today (the importer sets no SKU), but two shops cannot share a SKU if SKUs are ever used.
- `node migrate.mjs` without `--reset` re-runs every file, including `04_seed.sql` and the files that `17_`/`19_` replace. That is a foot-gun on the live database. It is documented in CLAUDE.md but not guarded.
- `migrate.mjs` and `import-excel.mjs` fall back to `DATABASE_URL` when `ADMIN_DATABASE_URL` is missing.

## 5. How to re-run everything

```bash
# production-mode regression (throwaway DB only: these suites write data)
node migrate.mjs --reset && for f in 99_test_{dayclose,reports,logo,paywall,operator,discount}.sql; do psql "$DATABASE_URL" -f $f; done
pwsh ./test-api.ps1 -Api http://127.0.0.1:3000

# UAT
npm run uat:db:reset
UAT_OPERATOR_KEY=... npm run uat:test -- --api https://<uat-host>
```

# GentsThriftKe UAT / Demo environment

A separate copy of GentsThriftKe for **sales demos, client onboarding, training and testing**.
It runs the same code as the live shop, on its own server and its own database, with invented data.
Nothing done in UAT can reach the live shop, and the live shop behaves exactly as it did before.

- QA results and defects: [`uat/QA-REPORT.md`](uat/QA-REPORT.md)
- Settings template: [`uat/env.uat.example`](uat/env.uat.example)

---

## 1. How UAT is kept apart from production

| | Production (live shop) | UAT / Demo |
|---|---|---|
| Web service | existing Render service, deploys `main` | **new** Render service, deploys branch `uat` |
| URL | `gentsthriftke.onrender.com` | e.g. `gentsthriftke-uat.onrender.com` |
| Database | existing Neon project | **separate Neon project** (never another database or branch in the live project) |
| `APP_ENV` | unset | `uat` |
| `JWT_SECRET` | live value | **new** value (a live sign-in token is useless on UAT, and vice versa) |
| DB passwords, operator key | live values | new UAT-only values |
| Admin connection variable | `ADMIN_DATABASE_URL` | `UAT_ADMIN_DATABASE_URL` (a different name on purpose) |
| Data | real shops | two invented shops, rebuilt on demand |
| Browser storage | its own origin | its own origin (different host), so phones never mix queues or sessions |
| External services | none except Neon (no email, SMS or payment API in the code) | same; the paywall shows "DEMO ONLY" and never the live till |

**Why a separate Neon project, not just another database:** Postgres roles (`gt_app`, `gt_owner`,
`gt_attendant`) belong to the whole server. Rebuilding UAT drops and re-creates them and sets
`gt_app`'s password. Next to the live database, that would change the live login and take the shop
offline. Both the builder and the UAT server check for this and refuse (see below).

### Safety locks (all tested, see the QA report)

The UAT **server** (`APP_ENV=uat`) will not start unless all of these hold:

1. `DATABASE_URL` is not on a host listed in `PROTECTED_DB_HOSTS`, and that list is not empty.
2. It connects as the restricted `gt_app` role.
3. No other database on that server uses `gt_app` (a shared server means production is next door).
4. The database has the UAT marker (`gt_uat.environment`, in its own schema so rebuilds keep it). Only
   `uat/build-db.mjs` creates it and production never has it, so even a correct-looking URL to the live database fails here.
5. `DEBUG_SECRET` and `ADMIN_DATABASE_URL` are not set on the service.

The UAT **builder** (`uat/build-db.mjs`), which wipes a database, refuses unless:

1. `APP_ENV=uat` is set, and it reads only `UAT_ADMIN_DATABASE_URL` (never `ADMIN_DATABASE_URL` or `DATABASE_URL`).
2. The host is not protected, and no other database on the server uses the app roles.
3. The database is empty (`--init`) or already marked UAT (`--yes`). A database with tables but no
   marker is treated as production and **never** wiped, whatever flags are passed.

The UAT **test suite** refuses to run unless `/health` answers `"env":"uat"`.
The UAT **import wrapper** refuses any database without the marker.

---

## 2. What changed in the repository

| File | Change | Why |
|---|---|---|
| `lib/environment.js` | **new** | Reads `APP_ENV`; UAT start-up safety checks; adds the UAT strip, title label, `noindex` and demo sign-in buttons to pages *as they are served* (the HTML files are not edited). |
| `server.js` | small, gated edits | Loads the environment; in UAT only: safety checks before listening, `X-Environment`/`X-Robots-Tag` headers, `robots.txt`, `env` in `/health` and log lines, demo paywall wording, debug route never mounted. Adds an opt-in `TRUST_PROXY` (unset = old behaviour). **Adds `pool.on('error')`** (defect GT-UAT-002, see section 8). |
| `uat/build-db.mjs` | **new** | Builds UAT from the **real** `migrate.mjs` and the real numbered migrations (copied to a scratch folder without `04_seed.sql`), then adds the marker and demo data. The schema cannot drift from production. |
| `uat/sql/uat_marker.sql` | **new** | The marker table. Not a numbered migration, so `migrate.mjs` can never apply it to production. |
| `uat/sql/demo_seed.sql` | **new** | Two invented shops; about six weeks of trading dated relative to today; all written through the app's own stored procedures. |
| `uat/smoke-test.mjs` | **new** | 101-check UAT acceptance suite (Node, runs on Windows too). |
| `uat/import-excel.mjs` | **new** | Onboarding rehearsal: runs the unchanged `import-excel.mjs` against UAT only. |
| `uat/make-sample-workbook.mjs`, `uat/samples/sample-shop-inventory.xlsx` | **new** | An invented shop's spreadsheet for onboarding practice. |
| `uat/env.uat.example` | **new** | Every UAT setting, documented. |
| `.github/workflows/ci.yml` | new `uat` job | Builds UAT on its own throwaway server, checks the guards, runs the suite, rebuilds under load, runs it again. The existing job is unchanged. |
| `.github/workflows/uat-reset.yml` | **new** | Nightly (00:30 EAT) and on-demand rebuild of the UAT database. |
| `.gitignore` | 2 lines | `.env.uat` and `uat/.build/`. Before this, a `.env.uat` file was **not** ignored. |
| `package.json` | scripts only | `uat:start`, `uat:db:check`, `uat:db:init`, `uat:db:reset`, `uat:import:excel`, `uat:test`. No new dependencies. |

Unchanged: every `NN_*.sql` migration, `migrate.mjs`, `gentsthrift.html`, `operator.html`,
`public/sync.js`, `import-excel.mjs`, the security model.

---

## 3. One-time setup (about 30 minutes)

### 3.1 Merge the code
1. Push branch `feature/uat-environment`, open a PR to `main`, wait for CI (both `test` and `uat` jobs) to go green, merge.
   Production redeploys with no visible change (section 8 explains the one behavioural change).
2. Create the UAT branch from `main`: `git push origin main:uat`.

### 3.2 UAT database (Neon)
1. In Neon, **create a new project** (for example `gentsthriftke-uat`), region close to the live one. Do not add a database or branch to the live project.
2. Copy its owner connection string (`neondb_owner`). This is `UAT_ADMIN_DATABASE_URL`.
3. Copy **only the host** of the *live* connection string into `PROTECTED_DB_HOSTS`.

### 3.3 Build it (from your laptop)
```powershell
Copy-Item uat\env.uat.example .env.uat     # then fill it in: UAT values only
npm run uat:db:check                        # prints what it found; changes nothing
npm run uat:db:init                         # first build into the empty UAT database
```
Expected: `Demo Mitumba Menswear: 4 staff, 26 products, ~210 sales, 37 shifts`.

### 3.4 UAT web service (Render)
New **Web Service**, same GitHub repo:
- Branch: `uat` · Build: `npm ci` · Start: `node server.js` · Health check path: `/health`
- Environment variables: the *web service* block of `uat/env.uat.example` (`APP_ENV`, `PROTECTED_DB_HOSTS`,
  `PGSSL`, `DATABASE_URL` for `gt_app` on the UAT project, a **new** `JWT_SECRET`, `UAT_DEMO_LOGINS`,
  `UAT_LABEL`, `TRUST_PROXY=1`, `LOG_LEVEL`). **Do not** use "copy environment from" the live service.
- After deploy, the log must show `UAT · Demo: safety checks passed, this is NOT the live shop`.
  If it shows `UAT safety check failed`, it lists what to fix, and the service serves nothing until then.

Check: open the URL. The brass "UAT · Demo" strip and the demo account buttons should be visible.

### 3.5 Nightly reset (optional, recommended)
GitHub → Settings → Environments → **New environment `uat`**:
- Secrets: `UAT_ADMIN_DATABASE_URL`, `UAT_APP_DB_PASSWORD`, `UAT_OPERATOR_KEY`
- Variables: `PROTECTED_DB_HOSTS`, `UAT_URL`

Then Actions → **UAT reset** → *Run workflow* to try it. It also runs nightly at 00:30 Nairobi time.

### 3.6 Monitoring
- Render: health checks on `/health`; the logs are JSON and every UAT line carries `"env":"uat"`.
- A free uptime monitor (for example UptimeRobot) on `https://<uat>/health`, alerting when the body does not contain `"env":"uat"`.
- On Render's free plan the UAT service sleeps after about 15 minutes idle and takes 30 to 60 seconds to wake. Open it a couple of minutes before a demo. Keeping it awake with a pinger uses free instance hours, which are shared with the live service if that is also on the free plan.

---

## 4. Using UAT

### Demo accounts
| Shop | Role | Phone | PIN |
|---|---|---|---|
| Demo Mitumba Menswear | Owner | 254700000101 | 1234 |
| | Attendant | 254700000102 | 5678 |
| | Attendant | 254700000103 | 2468 |
| | Former attendant (deactivated, cannot sign in) | 254700000109 | 9999 |
| Sandbox Practice Shop | Owner | 254700000201 | 1111 |
| | Attendant | 254700000202 | 2222 |

The first three are one-tap buttons on the UAT sign-in screen (`UAT_DEMO_LOGINS`).
If a visitor changes a demo PIN, the next reset puts it back.

### A 10-minute sales demo
1. **Attendant's phone** (Demo attendant): the Sell tab, a two-item sale with M-Pesa, then one on credit with a customer name. Show that there are no cost prices anywhere.
2. **Offline**: switch on flight mode, make a sale, show it queued, switch flight mode off, show it sync.
3. **Owner** (Demo owner): Dashboard (stock value, slow movers, debtors, unpaid bills) and Money (today's sales, the void button, cash-outs).
4. **Shift report**: find a day with a KES 200 shortage. The owner sees the variance; the attendant never does.
5. **Reports**: week and month are free; the year report shows the KES 100 day-pass lock with "DEMO ONLY" instructions.
6. **Team**: add an attendant, reset a PIN, and show the deactivated former attendant.

### Onboarding rehearsal (a prospect's own spreadsheet)
```powershell
npm run uat:import:excel -- --file uat\samples\sample-shop-inventory.xlsx `
  --new-shop "Their Shop (Demo)" --owner-name "Owner" --owner-phone 254700000301 --owner-pin 1234
# read the dry-run changes and warnings, then repeat with --apply
```
Then sign in on UAT as `254700000301` / `1234`. Use this with the prospect's real workbook to show them
their own stock in the app before anything touches production. Their data is wiped by the next reset.

### Reset now
Actions → UAT reset → Run workflow, or from your laptop: `npm run uat:db:reset`.
The running UAT service keeps working, because the `gt_app` password is kept stable across rebuilds.

---

## 5. Promoting code: UAT first, then production

```
feature branch ──PR──▶ main  (CI: prod suites + UAT job) ──▶ live Render service
                         │
                         └── git push origin main:uat ──▶ UAT Render service
```
- Normal release: merge to `main` (production), then `git push origin main:uat` so UAT matches production again.
- To try a change on UAT before production: `git push origin <feature-branch>:uat`, test on UAT, then open the PR to `main`.
  Afterwards bring UAT back in line with `git push --force-with-lease origin main:uat`.
- A new migration file (`20_*.sql`) reaches UAT the next time the database is rebuilt (`npm run uat:db:reset`).
  Production keeps its own migration process. Nothing in UAT runs migrations against production.

---

## 6. Rollback

| Problem | Action | Effect on production |
|---|---|---|
| Bad UAT deploy | Render → UAT service → Deploys → *Rollback* to the previous deploy, or `git push --force-with-lease origin <good-sha>:uat` | none |
| UAT data messed up | `npm run uat:db:reset` (or the workflow) | none |
| UAT must go dark now | Render → UAT service → *Suspend* | none |
| Remove UAT entirely | Suspend/delete the UAT Render service, delete the UAT Neon project, delete the `uat` GitHub environment and branch | none |
| Undo this change on production | `git revert <merge-sha>` on `main`. The only behavioural change to undo is the `pool.on('error')` crash fix. | the old crash-on-dropped-connection returns |

---

## 7. Tests

| Suite | Command | Result on this branch |
|---|---|---|
| SQL security/logic (CI) | `psql … -f 99_test_*.sql` | 549 passed, 0 failed |
| API regression, production mode | `pwsh ./test-api.ps1` | 214 passed, 0 failed (same as `main`) |
| UAT acceptance | `npm run uat:test -- --api https://<uat>` | 101 passed, 0 failed |
| UAT browser checks (phone and desktop, light and dark) | Playwright script, see QA report | 19 passed, 0 failed |
| Safety-lock checks | see QA report section 3 | 18 refusals + 1 positive start, all as designed |

`npm run uat:test` writes test data (one sale and its void in the demo shop, and products, staff and a
bill in the Sandbox). Reset before a client demo if you want the demo pristine.

---

## 8. Risks and production-impact notes

- **Behaviour change in production: one.** `pool.on('error')` stops the API process crashing when the database
  closes an idle connection (defect GT-UAT-002, reproduced on the current code). Nothing else changes when `APP_ENV` is unset:
  `/`, `/operator` and `/sync.js` are served byte-for-byte as before, `/health` returns the same body, no new headers,
  no new routes, and the full API suite passes unchanged.
- **`TRUST_PROXY` is not switched on for production.** It fixes GT-UAT-001, but the right hop count depends on Render's
  proxy chain. Verify it on UAT first (section 3.4 sets `TRUST_PROXY=1`): after a few requests, `remoteAddress` in the UAT
  logs should equal your phone's public IP. Then set the same value on the live service.
- **Human error in settings is the main remaining risk.** The locks above catch a UAT pointed at production;
  they cannot stop someone pasting UAT values into the *live* service. Keep the two services' settings separate and never use "copy environment".
- **Demo PINs are public on the UAT sign-in page.** That is intended. Don't reuse them for anything real, and keep the UAT JWT secret different from the live one.
- **Known defects** that apply to production too are listed with reproduction steps in `uat/QA-REPORT.md`. None of them were fixed here, except GT-UAT-002.

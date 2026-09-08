# GentsThriftKe Shop App — Project Handoff

## Project goal

Turn the existing, already-verified GentsThriftKe shop backend into a phone-friendly shop-floor app that works offline and synchronizes safely when connectivity returns.

The owner should be able to share the hosted link with the attendant/owner for testing during the week. The app must remain phone-friendly, preserve the existing PostgreSQL security model, and avoid turning the database into a client-managed system.

## Current public test link

`https://cnvs_2rbnrjkwcj8hparqpwmq48wkp1-00-3kbsoklzywjbr.janeway.replit.dev`

The endpoint was verified publicly after the latest restart:

- `/health` returns HTTP 200.
- `/` serves the phone app.
- The owner signs in with the currently configured owner credentials.

Do not put credentials in this document, source code, URLs, screenshots, or commit history.

## Product behavior

### Login and roles

- Phone-number and PIN login.
- Owner and attendant roles.
- Owner-only views/actions:
  - Money
  - Dashboard
  - Cost prices
  - Price changes
  - Stock deliveries
  - Write-offs
  - Shift reports
- Attendants can:
  - Sell stock
  - View selling catalogue and stock counts
  - Open/close their own shift
- The database, not only JavaScript conditionals, enforces role boundaries.

### Offline-first sales

- Catalogue is cached in IndexedDB.
- Sales are queued durably in an IndexedDB outbox.
- Sales update the UI optimistically.
- Queue replay happens on startup and when connectivity returns.
- Failed operations use retry/backoff behavior.
- Authentication expiry returns the user to login.
- Sync operations are idempotent through client UUIDs.
- A mixed batch can contain a failed operation without blocking a valid operation.
- Duplicate replay must not duplicate stock movement or sales.

### Phone prompts

The browser-native `prompt()` dialog was replaced with a branded in-app modal:

**GentsThriftKe says…**

It is used for:

- Opening float
- Closing-shift counted cash

It preserves the original behavior:

- Blank opening float means zero.
- Cancel leaves the shift unopened.
- An already-open shift is handled by the backend response.

## Existing backend that must remain protected

These files are verified and intentionally unchanged:

- `backend/01_schema.sql`
- `backend/02_logic.sql`
- `backend/03_security.sql`
- `backend/04_seed.sql`
- `backend/99_test.sql`
- `backend/migrate.mjs`

Do not replace the raw SQL model with an ORM, do not remove the append-only stock ledger, and do not make sales mutable.

The API connects as the restricted `gt_app` role. Each request:

1. Starts a transaction.
2. Sets `app.staff_id`.
3. Uses `SET LOCAL ROLE gt_owner` or `SET LOCAL ROLE gt_attendant`.
4. Commits or rolls back.

The API must never run as the database owner in a deployed environment.

## Files added or changed

### `backend/server.js`

- Serves `/` and `/sync.js` from the same origin.
- Keeps API and phone app same-origin; no permissive CORS was added.
- Supports normal HTTP when TLS variables are absent.
- Supports optional HTTPS with:
  - `SSL_PFX_PATH`
  - `SSL_PFX_PASS`
  - Or `SSL_KEY_PATH` and `SSL_CERT_PATH`
- When HTTPS is configured:
  - Public HTTPS runs on `PORT`.
  - Internal HTTP fallback runs on `HTTP_INTERNAL_PORT`, default `30001`.
- Adds opt-in `POST /debug/reset-owner`.
- Debug route behavior:
  - Returns 404 unless `DEBUG_SECRET` is configured.
  - Only accepts localhost requests.
  - Requires `x-debug-secret`.
  - Must remain disabled in production.
- Proxied requests preserve the originating address through `x-forwarded-for` so the localhost guard remains meaningful.

### `gentsthrift.html`

- New responsive phone UI.
- Login screen.
- Sell tab.
- Stock tab.
- Owner-only Money and Dashboard tabs.
- Shift open/close flows.
- Online/offline and queued-operation status.
- Branded amount modal using “GentsThriftKe says…”.

### `public/sync.js`

- Direct IndexedDB implementation; no extra IndexedDB dependency.
- Session storage.
- Catalogue cache.
- Durable outbox.
- Optimistic queueing.
- Replay and retry/backoff.
- Online/offline event handling.
- 401 handling.
- Catalogue refresh.
- Startup replay.

### `.replit`

Validated startup command:

- Prefers `APP_DATABASE_URL`.
- Falls back to `DATABASE_URL`.
- In this workspace only, reads missing local values from `backend/.env`.
- Requires a 32-character-or-longer `JWT_SECRET`.
- Defaults `PGSSL=require`.
- Defaults `PORT=3000`.
- Passes optional TLS and debug variables.
- Starts `backend/server.js`.

The local fallback is only for this workspace. A deployed project should use Replit environment variables/secrets and the restricted app-role connection.

### `backend/env.example`

Documents:

- `DATABASE_URL`
- `JWT_SECRET`
- `PORT`
- `PGSSL`
- `DEBUG_SECRET`
- Optional PFX/PEM TLS paths
- `HTTP_INTERNAL_PORT`

### Acceptance scripts

- `backend/test-api.sh`
- `backend/test-sync.sh`
- `backend/test-api.ps1`

Owner and attendant credentials are configurable through environment variables:

```bash
OWNER_PHONE=...
OWNER_PIN=...
ATTENDANT_PHONE=...
ATTENDANT_PIN=...
```

The scripts retain seeded defaults for a clean seeded database but can now test the current live credentials without editing source files.

### Windows helpers

- `scripts/generate-dev-cert.ps1`
- `scripts/install-dev-cert.ps1`

These create and trust a local development certificate for Windows. They are not needed for Replit hosting.

## Environment setup

For a deployed project, configure secrets/environment variables through the project environment or Replit Secrets:

```env
APP_DATABASE_URL=<restricted gt_app connection string>
JWT_SECRET=<long random secret>
PGSSL=require
PORT=3000
```

Optional local HTTPS:

```env
SSL_PFX_PATH=certs/server.pfx
SSL_PFX_PASS=<local certificate password>
HTTP_INTERNAL_PORT=30001
```

Optional debug recovery, local development only:

```env
DEBUG_SECRET=<local-only debug value>
```

Never paste any of these values into chat, source code, screenshots, or public documentation.

## Run commands

From the project root, the app starts through `.replit`.

Equivalent restricted-role command:

```bash
DATABASE_URL="$APP_DATABASE_URL" \
JWT_SECRET="$JWT_SECRET" \
PGSSL="${PGSSL:-require}" \
PORT="${PORT:-3000}" \
node backend/server.js
```

For Windows local development, configure the `.env` values and run:

```powershell
node backend/server.js
```

If HTTPS is enabled locally, use the HTTPS URL for the browser. If PowerShell/.NET cannot negotiate the self-signed HTTPS certificate, the API smoke test falls back to:

```text
http://127.0.0.1:30001
```

## Verification already completed

- All three database roles exist:
  - `gt_owner`
  - `gt_attendant`
  - `gt_app`
- API acceptance suite previously completed:
  - 20 passed
  - 0 failed
- Offline-sync acceptance suite previously completed:
  - 5 passed
  - 0 failed
- Browser IndexedDB outbox persistence/replay passed.
- Root UI and `/sync.js` serving passed.
- Optional HTTPS and port `30001` HTTP fallback passed using temporary development certificates.
- Owner sign-in was re-verified after restoring the currently supplied owner credentials.
- Current API connection was checked with `SELECT current_user` and returned `gt_app`.
- The branded amount modal was verified in a headless browser after owner login.
- The public hosted link was rechecked after restart and served the branded UI.

## Important current state

- The database contains test activity from prior API and sync acceptance runs.
- Do not run a destructive database reset without explicit confirmation.
- `backend/99_test.sql` previously stopped at its attendant-boundary section because the managed `neondb_owner` account cannot `SET ROLE gt_attendant`; this is an environment limitation, not a reason to weaken the SQL security model.
- The debug reset route currently contains the original seeded recovery values in code. Keep the route disabled unless explicitly needed for local development, and do not expose `DEBUG_SECRET`.

## Next project tasks

1. Put the code into a durable Replit project.
2. Configure `APP_DATABASE_URL` with the restricted `gt_app` connection.
3. Configure `JWT_SECRET` through Secrets.
4. Verify the deployment uses the project’s stable public URL.
5. Have the owner test:
   - Sign in
   - Open a shift
   - Record one sale
   - Refresh the page
   - Temporarily test offline queueing
   - Reconnect and confirm sync
   - Close the shift
6. Capture any workflow feedback before changing the SQL model.
7. Consider a clean database reset only after confirming the owner’s testing window is complete.

## Guardrails for future changes

- Do not change the SQL security files casually.
- Do not expose cost prices to attendants.
- Do not add permissive CORS when same-origin routes are available.
- Do not store credentials in frontend code.
- Do not commit `.env`, certificates, secrets, or real PINs.
- Do not make sales or ledger entries mutable.
- Keep sync operations idempotent.
- Before destructive database changes, ask for explicit confirmation.
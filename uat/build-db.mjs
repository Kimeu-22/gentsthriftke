#!/usr/bin/env node
/* ---------------------------------------------------------------------------
 * Build (or rebuild) the UAT / demo database from scratch.
 *
 *   npm run uat:db:check                 safety checks only, changes nothing   (build-db.mjs --check)
 *   npm run uat:db:init                  first build, into a new EMPTY database (build-db.mjs --init)
 *   npm run uat:db:reset                 wipe and rebuild the UAT database      (build-db.mjs --yes)
 *   npm run uat:db:reset -- --no-seed    rebuild with the schema only, no demo data
 *
 * It WIPES the database it is given, so it refuses to start unless every one
 * of these holds:
 *
 *   1. APP_ENV=uat is set.
 *   2. The connection comes from UAT_ADMIN_DATABASE_URL, a name used only by
 *      UAT. It never reads ADMIN_DATABASE_URL or DATABASE_URL, which is where
 *      the live admin connection lives, even if they are set in the shell.
 *   3. PROTECTED_DB_HOSTS is set, and the UAT host is not one of them.
 *   4. The database is either completely empty (with --init), or already carries
 *      the UAT marker, gt_uat.environment (with --yes). A database that has shop data but no marker
 *      is treated as production and is never touched, whatever flags are given.
 *
 * How it builds: the real migrate.mjs and the real numbered SQL files are copied
 * into uat/.build/ WITHOUT 04_seed.sql (that file carries the first shop's own
 * opening data), and migrate.mjs --reset is run there. The UAT schema is therefore
 * exactly production's schema, built by the same code, and nothing forks. Then
 * uat/sql/uat_marker.sql and uat/sql/demo_seed.sql are applied.
 *
 * UAT_APP_DB_PASSWORD keeps the gt_app password the same on every rebuild, so
 * the running UAT web service keeps working after a reset without a redeploy.
 * ------------------------------------------------------------------------- */

import { copyFile, mkdtemp, readdir, readFile, rm, symlink } from 'node:fs/promises';
import { spawn } from 'node:child_process';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import pg from 'pg';

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, '..');
// Staged outside the repo (and so outside any OneDrive-synced tree it may sit in):
// a folder under uat/ here would get its files locked by the sync agent moments
// after they're written, and a plain rmdir would then fail with EPERM on Windows.
const buildDir = await mkdtemp(join(tmpdir(), 'gt-uat-build-'));
const args = new Set(process.argv.slice(2));
const CHECK_ONLY = args.has('--check');
const INIT = args.has('--init');
const YES = args.has('--yes');
const SEED = !args.has('--no-seed');
const SKIP = new Set(['04_seed.sql']);         // first shop's real opening data: never in UAT
// the same rule migrate.mjs uses to choose its files
const isMigrationSql = name =>
  (/^0\d_.*\.sql$/.test(name) || (/^\d+_.*\.sql$/.test(name) && !/^99_.*\.sql$/.test(name)));

const die = (msg) => { console.error(`\n  REFUSED: ${msg}\n`); process.exit(2); };
const say = (msg) => console.log(`  ${msg}`);

/* ---------------------------------------------------------------- checks */
if ((process.env.APP_ENV || '').toLowerCase() !== 'uat') die('APP_ENV=uat is not set. This tool only builds UAT databases.');

const URL_ = process.env.UAT_ADMIN_DATABASE_URL;
if (!URL_) die('UAT_ADMIN_DATABASE_URL is not set (the owner connection of the UAT database, not production).');
let host;
try { host = new URL(URL_).hostname.toLowerCase(); } catch { die('UAT_ADMIN_DATABASE_URL is not a valid connection URL.'); }

const protectedHosts = String(process.env.PROTECTED_DB_HOSTS || '').split(',').map(h => h.trim().toLowerCase()).filter(Boolean);
if (!protectedHosts.length) die('PROTECTED_DB_HOSTS is empty. Put the live database host in it so this tool can refuse it.');
if (protectedHosts.some(p => host === p || host.endsWith(`.${p}`))) die(`${host} is listed in PROTECTED_DB_HOSTS. That is production.`);

const appPass = process.env.UAT_APP_DB_PASSWORD || '';
if (!CHECK_ONLY && appPass.length < 16) die('UAT_APP_DB_PASSWORD must be set (16+ characters) so the UAT web service keeps its login across rebuilds.');

const ssl = /neon\.tech|supabase|render\.com|railway/.test(URL_) || process.env.PGSSL === 'require'
  ? { rejectUnauthorized: false } : undefined;

const client = new pg.Client({ connectionString: URL_, ssl });
await client.connect().catch(e => die(`could not connect to ${host}: ${e.message}`));

const { rows: [state] } = await client.query(`
  SELECT current_database() AS db, current_user AS usr,
         to_regclass('public.staff') IS NOT NULL AS has_app,
         to_regclass('gt_uat.environment') IS NOT NULL AS has_marker,
         (SELECT count(*) FROM pg_tables WHERE schemaname = 'public')::int AS tables`);
let shops = null;
if (state.has_app) shops = (await client.query('SELECT count(*)::int AS n FROM shop').catch(() => ({ rows: [{ n: '?' }] }))).rows[0].n;

console.log(`\nUAT database: ${state.db} on ${host}, as ${state.usr}`);
say(`tables in public: ${state.tables}; app schema: ${state.has_app ? 'yes' : 'no'}; UAT marker: ${state.has_marker ? 'yes' : 'no'}${shops !== null ? `; shops: ${shops}` : ''}`);

/* Postgres roles belong to the whole server, not to one database. migrate.mjs --reset
 * drops and re-creates gt_app / gt_owner / gt_attendant and sets gt_app's password, so if
 * any OTHER database on this server also uses those roles (e.g. production living next to
 * UAT on the same Neon branch), a rebuild would change production's login and break it.
 * migrate.mjs grants gt_app CONNECT explicitly, so that grant is the tell. */
const { rows: siblings } = await client.query(`
  SELECT datname FROM pg_database
   WHERE NOT datistemplate AND datname <> current_database()
     AND (datacl::text LIKE '%gt_app=%' OR datacl::text LIKE '%gt_owner=%')`);
if (siblings.length) {
  await client.end();
  die(`another database on this server (${siblings.map(s => s.datname).join(', ')}) already uses the gt_app roles. `
    + 'Roles are shared across a server, so rebuilding UAT here would change that database\'s login too. '
    + 'Put UAT on its own server: a separate Neon PROJECT, not just another database or branch next to production.');
}

if (state.tables > 0 && !state.has_marker) {
  await client.end();
  die('this database already has tables but no UAT marker. It may be production or someone else\'s data, so it will not be wiped. '
    + 'Create a new, empty database for UAT (for example a separate Neon project) and use --init.');
}
if (CHECK_ONLY) { await client.end(); say('all safety checks passed (check only, nothing changed)'); process.exit(0); }
if (!state.has_marker && !INIT) { await client.end(); die('the database is empty. Pass --init to build UAT into it for the first time.'); }
if (state.has_marker && state.tables > 0 && !YES) { await client.end(); die('this will wipe and rebuild the UAT database. Pass --yes to confirm.'); }

/* ---------------------------------------------------------------- build */
// Let a running UAT API drop its connections cleanly so gt_app can be dropped and
// re-created. Managed hosts may not allow this; migrate.mjs copes if it fails.
await client.query(`SELECT pg_terminate_backend(pid) FROM pg_stat_activity
                     WHERE usename = 'gt_app' AND pid <> pg_backend_pid()`).catch(() => {});
// Mark the database BEFORE migrating. The marker lives in schema gt_uat, which
// migrate.mjs --reset does not drop, so a build that fails half way leaves a marked
// database that can simply be rebuilt with --yes.
await client.query(await readFile(join(here, 'sql', 'uat_marker.sql'), 'utf8'));
say('UAT marker written (gt_uat.environment)');
await client.end();

const files = (await readdir(root)).filter(f => isMigrationSql(f) && !SKIP.has(f)).sort();
await copyFile(join(root, 'migrate.mjs'), join(buildDir, 'migrate.mjs'));
for (const f of files) await copyFile(join(root, f), join(buildDir, f));
// migrate.mjs now lives outside the project tree, so plain ESM resolution of its
// bare `import pg from 'pg'` won't find node_modules by walking up from there.
// A junction back to the real node_modules fixes that without needing admin
// rights on Windows (unlike a symbolic link) and without copying node_modules.
await symlink(join(root, 'node_modules'), join(buildDir, 'node_modules'), 'junction');
say(`staged migrate.mjs + ${files.length} migrations (left out: ${[...SKIP].join(', ')})`);

const code = await new Promise(resolve => {
  // A clean environment for the child: only the UAT connection, under the name migrate.mjs expects.
  const env = { PATH: process.env.PATH, ADMIN_DATABASE_URL: URL_, APP_DB_PASSWORD: appPass, PGSSL: process.env.PGSSL || '' };
  const child = spawn(process.execPath, [join(buildDir, 'migrate.mjs'), '--reset'], { env, cwd: root });
  // migrate.mjs prints the gt_app URL with its password; keep that out of terminals and CI logs.
  const redact = s => s.toString().replace(/(DATABASE_URL=postgres(?:ql)?:\/\/gt_app:)[^@\s]+@/g, '$1********@');
  child.stdout.on('data', d => process.stdout.write(redact(d)));
  child.stderr.on('data', d => process.stderr.write(redact(d)));
  child.on('close', resolve);
});
// The database work is already done by this point -- a leftover staging folder of
// copied .sql files (no secrets in it) is untidy, never unsafe, so failing to
// delete it must not abort a build that otherwise succeeded.
await rm(buildDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 })
  .catch(e => say(`could not remove ${buildDir} (${e.message}) -- harmless, ignoring`));
if (code !== 0) die(`migrate.mjs failed (exit ${code}). The database is marked as UAT, so after fixing the error run again with --yes.`);

const c2 = new pg.Client({ connectionString: URL_, ssl });
await c2.connect();
try {
  say('re-granting the UAT marker to the new gt_app role');
  await c2.query(await readFile(join(here, 'sql', 'uat_marker.sql'), 'utf8'));
  // Record the files left out on purpose as handled. Without this, a later `migrate.mjs`
  // run against UAT would see them as never applied.
  await c2.query(
    `INSERT INTO public.schema_migrations (filename, note)
     SELECT unnest($1::text[]), 'left out of UAT on purpose'
     ON CONFLICT (filename) DO NOTHING`, [[...SKIP]]);
  if (SEED) {
    say('applying uat/sql/demo_seed.sql');
    await c2.query(await readFile(join(here, 'sql', 'demo_seed.sql'), 'utf8'));
  }
  if (process.env.UAT_OPERATOR_KEY) {
    await c2.query('SELECT sp_operator_set_key($1)', [process.env.UAT_OPERATOR_KEY]);
    say('operator key set from UAT_OPERATOR_KEY');
  }
  const { rows } = await c2.query(`
    SELECT sh.name,
           (SELECT count(*) FROM staff s WHERE s.shop_id = sh.id)::int AS staff,
           (SELECT count(*) FROM product p WHERE p.shop_id = sh.id)::int AS products,
           (SELECT count(*) FROM sale s WHERE s.shop_id = sh.id)::int AS sales,
           (SELECT count(*) FROM shift s WHERE s.shop_id = sh.id)::int AS shifts
      FROM shop sh ORDER BY sh.name`);
  console.log('\nUAT database ready:');
  for (const r of rows) say(`${r.name}: ${r.staff} staff, ${r.products} products, ${r.sales} sales, ${r.shifts} shifts`);
  console.log('\nThe web service connects as gt_app with UAT_APP_DB_PASSWORD (unchanged by rebuilds).\n');

  // The web service logs in through fn_authenticate_staff as gt_app, on its own connection,
  // before any staff session exists. Prove that works right now, on a fresh gt_app connection
  // (not this admin one), so a schema/grant problem is caught here with full diagnostics
  // instead of surfacing later as an unexplained 500 from the running server.
  const gtAppUrl = new URL(URL_); gtAppUrl.username = 'gt_app'; gtAppUrl.password = appPass;
  const c3 = new pg.Client({ connectionString: gtAppUrl.toString(), ssl });
  await c3.connect();
  try {
    await c3.query(`SELECT id, name, phone, role, shop_id FROM fn_authenticate_staff('0','0')`);
    say('gt_app can call fn_authenticate_staff (login will work)');
  } catch (e) {
    // One query per fact, run one at a time on each plain Client (which, unlike a Pool,
    // cannot pipeline concurrent queries) and each caught on its own: a throwing probe
    // (regprocedure input, has_function_privilege) must never hide the ones beside it
    // that would have succeeded.
    const probeAll = async (client, checks) => {
      const out = {};
      for (const [label, sql] of checks) {
        try { out[label] = (await client.query(sql)).rows[0]; }
        catch (err) { out[label] = `ERROR ${err.code}: ${err.message}`; }
      }
      return out;
    };
    const asGtApp = await probeAll(c3, [
      ['who',          `SELECT current_user, session_user`],
      ['search_path',  `SELECT current_setting('search_path') AS search_path`],
      ['fn_visible',   `SELECT to_regprocedure('fn_authenticate_staff(text,text)') IS NOT NULL AS fn_visible`],
      ['can_execute',  `SELECT has_function_privilege('fn_authenticate_staff(text,text)', 'EXECUTE') AS can_execute`],
      ['schema_usage', `SELECT has_schema_privilege(current_user, 'public', 'USAGE') AS schema_usage`],
    ]);
    // From the admin connection: does the function exist in pg_proc at all, and what does
    // IT think gt_app's grants are -- this is what tells "never created" apart from
    // "created, but gt_app specifically can't see or use it".
    const asAdmin = await probeAll(c2, [
      ['exists_in_pg_proc', `SELECT count(*)::int AS n FROM pg_proc WHERE proname = 'fn_authenticate_staff'`],
      ['granted_to_gt_app', `SELECT has_function_privilege('gt_app', 'fn_authenticate_staff(text,text)', 'EXECUTE') AS granted`],
      ['schema_usage_gt_app', `SELECT has_schema_privilege('gt_app', 'public', 'USAGE') AS usage`],
    ]);
    die(`gt_app cannot call fn_authenticate_staff: ${e.message}\n`
      + `  as gt_app:  ${JSON.stringify(asGtApp)}\n`
      + `  as admin:   ${JSON.stringify(asAdmin)}`);
  } finally {
    await c3.end().catch(() => {});
  }
} catch (e) {
  die(`post-migration step failed: ${e.message}`);
} finally {
  await c2.end().catch(() => {});
}

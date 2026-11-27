#!/usr/bin/env node
/* ---------------------------------------------------------------------------
 * Runs the schema files in order, then creates the restricted application role.
 *
 * Why this exists rather than a shell loop: 01-04 are plain SQL with no psql
 * meta-commands, so they run over a normal connection and this works the same
 * on Windows, macOS and Linux with no psql installed.
 *
 * (99_test.sql is different -- it uses \echo and \pset, so it does need psql.)
 *
 *   node migrate.mjs                        apply only the files not yet applied
 *   node migrate.mjs --reset                drop everything first, apply all files
 *   node migrate.mjs --baseline-through=N   once, for a database older than the
 *                                           history table: record files up to N
 *                                           as already applied. Runs none of them.
 *
 * Which files have run is kept in the table schema_migrations (29_). A recorded
 * file is never run again: several later files replace functions from earlier
 * ones, so re-running an old file would silently bring back old money logic.
 * ------------------------------------------------------------------------- */

import { readFile, readdir } from 'node:fs/promises';
import { createHash, randomBytes } from 'node:crypto';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';

const here = dirname(fileURLToPath(import.meta.url));
const sqlCandidates = [join(here, 'sql'), here, join(here, '..', 'sql')];
const HISTORY_FILE = '29_schema_migrations.sql';   // creates schema_migrations
const CHECK_FILE = 'check_migrations.sql';         // read-only proof of what a database contains

// Check the options before touching anything: a mistyped option must not turn into a normal run.
const args = process.argv.slice(2);
const reset = args.includes('--reset');
const baselineArg = args.find(a => a.startsWith('--baseline-through='));
const baselineThrough = baselineArg ? Number(baselineArg.slice('--baseline-through='.length)) : null;
const usage = m => {
  console.error(`\n  ${m}\n  Options: --reset, or --baseline-through=<file number>\n`);
  process.exit(1);
};
const unknown = args.filter(a => a !== '--reset' && a !== baselineArg);
if (unknown.length) usage(`Unknown option: ${unknown.join(' ')}`);
if (baselineArg && !(Number.isInteger(baselineThrough) && baselineThrough > 0)) usage('--baseline-through needs a file number, for example 28.');
if (baselineArg && reset) usage('--reset and --baseline-through cannot be used together.');

const ADMIN = process.env.ADMIN_DATABASE_URL || process.env.DATABASE_URL;
const isMigrationSql = name =>
  (/^0\d_.*\.sql$/.test(name) || (/^\d+_.*\.sql$/.test(name) && !/^99_.*\.sql$/.test(name)));

let sqlDir = null;
for (const candidate of sqlCandidates) {
  try {
    const entries = await readdir(candidate);
    if (entries.some(name => isMigrationSql(name))) {
      sqlDir = candidate;
      break;
    }
  } catch {
    // Try the next candidate.
  }
}

if (!sqlDir) {
  console.error('\nNo migration SQL files were found in the backend folder or a nearby sql directory.');
  console.error(`Looked in: ${sqlCandidates.join(', ')}\n`);
  process.exit(1);
}

if (!ADMIN) {
  console.error('\nSet ADMIN_DATABASE_URL (or DATABASE_URL) to the owner connection string.');
  console.error('Neon gives you this on the project dashboard.\n');
  process.exit(1);
}

const ssl = /neon\.tech|supabase|render\.com|railway/.test(ADMIN) || process.env.PGSSL === 'require'
  ? { rejectUnauthorized: false }
  : undefined;

const client = new pg.Client({ connectionString: ADMIN, ssl });

const step = m => console.log(`  ${m}`);

// A deliberate stop with an explanation, as opposed to an unexpected error.
class Refusal extends Error {}
const refuse = m => { throw new Refusal(m); };

const num = f => Number.parseInt(f, 10);
const exists = async rel =>
  (await client.query('SELECT to_regclass($1) IS NOT NULL AS ok', [rel])).rows[0].ok;
// Line endings are normalised so a Windows and a Linux checkout give the same checksum.
const checksum = text => createHash('sha256').update(text.replace(/\r\n/g, '\n')).digest('hex');

async function appliedFiles() {
  if (!await exists('public.schema_migrations')) return new Set();
  const { rows } = await client.query('SELECT filename FROM public.schema_migrations');
  return new Set(rows.map(r => r.filename));
}

/* Record an older database's files as already applied. It runs none of them. The number
 * given by the operator is checked against the database itself: too high would skip a file
 * that never ran, too low would run a file a second time. */
async function recordBaseline(files, through) {
  const already = await appliedFiles();
  if (already.size) refuse(`This database already has a migration history (${already.size} files). A baseline is recorded once only.`);

  const { rows: proofs } = await client.query(await readFile(join(sqlDir, CHECK_FILE), 'utf8'));
  const provable = proofs.map(p => num(p.file));
  if (!provable.includes(through)) {
    refuse(`Cannot prove a baseline through ${through}. ${CHECK_FILE} can prove files up to ${Math.max(...provable)}, but not seed file 04.`);
  }
  const list = ps => ps.map(p => `    ${p.file}  (${p.proof})`).join('\n');
  const missing = proofs.filter(p => num(p.file) <= through && !p.present);
  const later = proofs.filter(p => num(p.file) > through && p.present);
  if (missing.length) refuse(`These files are NOT in this database, so they cannot be recorded as applied:\n${list(missing)}`);
  if (later.length) refuse(`These later files ARE in this database, so a normal run would apply them a second time:\n${list(later)}`);

  const done = files.filter(f => num(f) <= through);
  const sums = [];
  for (const f of done) sums.push(checksum(await readFile(join(sqlDir, f), 'utf8')));

  await client.query(await readFile(join(sqlDir, HISTORY_FILE), 'utf8'));   // safe to re-run
  await client.query(
    `INSERT INTO public.schema_migrations (filename, checksum, note)
     SELECT f, c, 'baseline' FROM unnest($1::text[], $2::text[]) AS t(f, c)`, [done, sums]);
  step(`recorded ${done.length} files up to ${through} as already applied (none of them was run)`);
}

/* Apply, in order, the files this database has not had. Returns the names it ran. */
async function applyPending(files) {
  const applied = await appliedFiles();

  // An existing database with no history: never guess what has run.
  if (!applied.size && await exists('public.staff')) {
    refuse('This database already has tables but no migration history, so nothing was run.\n'
      + `  1) Run ${CHECK_FILE} (read-only) to see which files it contains.\n`
      + '  2) node migrate.mjs --baseline-through=<the last file it contains>\n'
      + '  3) node migrate.mjs\n'
      + '  A throwaway database can simply be rebuilt with --reset.');
  }

  const pending = files.filter(f => !applied.has(f));
  const newest = Math.max(0, ...[...applied].map(num));
  const outOfOrder = pending.filter(f => num(f) < newest);
  if (outOfOrder.length) {
    refuse(`Out of order, so nothing was run. This database is at file ${newest}, but these earlier files are not recorded:\n`
      + outOfOrder.map(f => `    ${f}`).join('\n')
      + '\n  Running an old file now could bring back old logic. Find out why it is missing first.');
  }
  if (applied.size) step(`${files.length - pending.length} files already applied`);
  if (!pending.length) step('nothing new to apply');

  const unrecorded = [];             // on a new database, files 01-28 run before the table exists
  for (const f of pending) {
    step(`applying ${f}`);
    const text = await readFile(join(sqlDir, f), 'utf8');
    await client.query(text);
    unrecorded.push([f, checksum(text)]);
    if (await exists('public.schema_migrations')) {
      while (unrecorded.length) {
        await client.query(
          'INSERT INTO public.schema_migrations (filename, checksum) VALUES ($1, $2) ON CONFLICT (filename) DO NOTHING',
          unrecorded.shift());
      }
    }
  }
  return pending;
}

try {
  await client.connect();
  const { rows: [who] } = await client.query('SELECT current_database() db, current_user usr');
  console.log(`\nConnected to ${who.db} as ${who.usr}\n`);

  if (reset) {
    step('dropping existing objects');
    // Roles survive a schema drop, and 03_security.sql would then fail on
    // CREATE ROLE. Clear both.
    await client.query(`DROP SCHEMA IF EXISTS public CASCADE; CREATE SCHEMA public;`);
    for (const r of ['gt_app', 'gt_owner', 'gt_attendant']) {
      await client.query(`DROP OWNED BY ${r} CASCADE`).catch(() => {});
      await client.query(`DROP ROLE IF EXISTS ${r}`).catch(() => {});
    }
    await client.query(`GRANT ALL ON SCHEMA public TO CURRENT_USER`);
  }

  const files = (await readdir(sqlDir)).filter(f => isMigrationSql(f)).sort();

  if (baselineThrough !== null) {
    await recordBaseline(files, baselineThrough);
    console.log('\nDone. Roles and passwords were not touched. Run `node migrate.mjs` to apply any newer files.\n');
  } else {
    const ran = await applyPending(files);
    await finishRoles(who, ran);
  }
} catch (e) {
  if (e instanceof Refusal) console.error(`\n  REFUSED: ${e.message}\n`);
  else {
    console.error(`\n  Failed: ${e.message}`);
    if (e.position) console.error(`  at character ${e.position}`);
  }
  process.exitCode = 1;
} finally {
  await client.end().catch(() => {});
}

async function finishRoles(who, ran) {
  // The role separation is the whole point of the design. If CREATE ROLE was
  // silently refused by a managed provider, say so loudly rather than handing
  // back a database where the attendant can read the cost prices.
  const { rows: roles } = await client.query(
    `SELECT rolname FROM pg_roles WHERE rolname IN ('gt_owner','gt_attendant','gt_app')`);
  if (roles.length !== 3) {
    console.error(`\n  Only ${roles.length} of 3 roles exist: ${roles.map(r => r.rolname).join(', ') || 'none'}`);
    console.error('  Your database user cannot create roles, so the attendant boundary');
    console.error('  does not exist. Use a provider that allows CREATE ROLE (Neon and');
    console.error('  Supabase both do) rather than working around this.\n');
    process.exit(1);
  }
  step('all three roles present');

  // Set gt_app's password only when there is a reason to. Changing it on an ordinary run
  // would lock the running web service out of its own database.
  const { rows: [app] } = await client.query(`SELECT rolcanlogin FROM pg_roles WHERE rolname = 'gt_app'`);
  const newRoles = reset || ran.includes('03_security.sql') || !app.rolcanlogin;
  if (!newRoles && !process.env.APP_DB_PASSWORD) {
    step('gt_app password left unchanged');
    console.log('\nDone.\n');
    return;
  }

  const pass = process.env.APP_DB_PASSWORD || randomBytes(24).toString('base64url');
  // ALTER ROLE takes no bind parameters, so the password has to be inlined.
  // Escape it properly rather than trusting that APP_DB_PASSWORD is tame.
  const lit = `'${String(pass).replace(/'/g, "''")}'`;
  await client.query(`ALTER ROLE gt_app LOGIN PASSWORD ${lit}`);
  await client.query(`GRANT CONNECT ON DATABASE ${who.db} TO gt_app`);
  step('gt_app can now log in');

  const u = new URL(ADMIN);
  u.username = 'gt_app';
  u.password = pass;

  console.log(`
Done. Put this in your .env as DATABASE_URL — it is the restricted role the
API must run as. Do not run the API as the owner role.

DATABASE_URL=${u.toString()}
`);
}

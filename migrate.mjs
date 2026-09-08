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
 *   node scripts/migrate.mjs              run migrations, create gt_app
 *   node scripts/migrate.mjs --reset      drop everything first
 * ------------------------------------------------------------------------- */

import { readFile, readdir } from 'node:fs/promises';
import { randomBytes } from 'node:crypto';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';

const here = dirname(fileURLToPath(import.meta.url));
const sqlCandidates = [join(here, 'sql'), here, join(here, '..', 'sql')];
const reset = process.argv.includes('--reset');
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
  for (const f of files) {
    step(`applying ${f}`);
    await client.query(await readFile(join(sqlDir, f), 'utf8'));
  }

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
} catch (e) {
  console.error(`\n  Failed: ${e.message}`);
  if (e.position) console.error(`  at character ${e.position}`);
  process.exit(1);
} finally {
  await client.end().catch(() => {});
}

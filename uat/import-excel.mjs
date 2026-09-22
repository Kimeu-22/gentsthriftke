#!/usr/bin/env node
/* ---------------------------------------------------------------------------
 * Onboarding rehearsal: import a prospect's spreadsheet into UAT, never production.
 *
 *   npm run uat:import:excel -- --file uat/samples/sample-shop-inventory.xlsx \
 *     --new-shop "Mama Njeri Mitumba" --owner-name "Njeri" --owner-phone 254700000301 --owner-pin 1234 --apply
 *
 * The real importer (import-excel.mjs) reads ADMIN_DATABASE_URL, which on an
 * operator's laptop is the LIVE admin connection. This wrapper checks that
 * UAT_ADMIN_DATABASE_URL is a marked UAT database (same rules as build-db.mjs),
 * then runs the unchanged import-excel.mjs with ONLY that connection in its
 * environment, so a stray ADMIN_DATABASE_URL in the shell can never be used.
 * ------------------------------------------------------------------------- */

import { spawn } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';

const here = dirname(fileURLToPath(import.meta.url));
const die = m => { console.error(`\n  REFUSED: ${m}\n`); process.exit(2); };

if ((process.env.APP_ENV || '').toLowerCase() !== 'uat') die('APP_ENV=uat is not set.');
const url = process.env.UAT_ADMIN_DATABASE_URL;
if (!url) die('UAT_ADMIN_DATABASE_URL is not set.');
const host = new URL(url).hostname.toLowerCase();
const protectedHosts = String(process.env.PROTECTED_DB_HOSTS || '').split(',').map(h => h.trim().toLowerCase()).filter(Boolean);
if (!protectedHosts.length) die('PROTECTED_DB_HOSTS is empty.');
if (protectedHosts.some(p => host === p || host.endsWith(`.${p}`))) die(`${host} is a protected (production) host.`);

const ssl = /neon\.tech|supabase|render\.com|railway/.test(url) || process.env.PGSSL === 'require' ? { rejectUnauthorized: false } : undefined;
const c = new pg.Client({ connectionString: url, ssl });
await c.connect().catch(e => die(`could not connect: ${e.message}`));
const { rows: [m] } = await c.query(`SELECT to_regclass('gt_uat.environment') IS NOT NULL AS ok`);
await c.end();
if (!m.ok) die('that database has no UAT marker, so it is treated as production. Build UAT with `npm run uat:db:init` first.');
console.log(`  UAT database confirmed (${host}). Running import-excel.mjs against it.\n`);

const env = { PATH: process.env.PATH, ADMIN_DATABASE_URL: url, PGSSL: process.env.PGSSL || '' };
const child = spawn(process.execPath, [join(here, '..', 'import-excel.mjs'), ...process.argv.slice(2)], { env, stdio: 'inherit' });
child.on('close', code => process.exit(code ?? 1));

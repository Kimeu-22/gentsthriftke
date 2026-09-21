#!/usr/bin/env node
/* ---------------------------------------------------------------------------
 * For the APP OPERATOR only: approve or reject the KES 100 payments owners send
 * to unlock a quarter, half-year or year report (17_report_paywall.sql).
 *
 * Owners pay by M-Pesa and send the 10-character M-Pesa code in the app. Check each
 * one against YOUR OWN M-Pesa statement (right code, KES 100 received, right time)
 * before approving. This connects with ADMIN_DATABASE_URL, so owners can never
 * approve their own payments.
 *
 * Usage (from backend/, with .env holding ADMIN_DATABASE_URL):
 *   node --env-file=.env operator-reports.mjs list [--all]
 *   node --env-file=.env operator-reports.mjs approve <id> [--operator "Your name"] [--apply]
 *   node --env-file=.env operator-reports.mjs reject  <id> --note "Why" [--operator "Your name"] [--apply]
 *
 * <id> is the first 8 (or more) characters of the id shown by "list".
 * approve/reject only print what they would do until you add --apply.
 * ------------------------------------------------------------------------- */

import pg from 'pg';

function parseArgs(argv) {
  const out = { _: [], apply: false, all: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--apply') out.apply = true;
    else if (a === '--all') out.all = true;
    else if (a.startsWith('--')) { out[a.slice(2)] = argv[i + 1]; i++; }
    else out._.push(a);
  }
  return out;
}

const periodLabel = (granularity, start) => {
  const y = start.slice(0, 4), m = Number(start.slice(5, 7));
  if (granularity === 'quarter') return `Q${Math.floor((m - 1) / 3) + 1} ${y}`;
  if (granularity === 'half') return `${m <= 6 ? 'H1 (Jan-Jun)' : 'H2 (Jul-Dec)'} ${y}`;
  return `Year ${y}`;
};

const args = parseArgs(process.argv.slice(2));
const [command, idArg] = args._;
if (!process.env.ADMIN_DATABASE_URL) {
  console.error('ADMIN_DATABASE_URL is not set. Run with: node --env-file=.env operator-reports.mjs ...');
  process.exit(1);
}
if (!['list', 'approve', 'reject'].includes(command)) {
  console.error('Usage: operator-reports.mjs list [--all] | approve <id> [--apply] | reject <id> --note "why" [--apply]');
  process.exit(1);
}

const ADMIN = process.env.ADMIN_DATABASE_URL;
const ssl = /neon\.tech|supabase|render\.com|railway/.test(ADMIN) || process.env.PGSSL === 'require' ? { rejectUnauthorized: false } : undefined;
const client = new pg.Client({ connectionString: ADMIN, ssl });
await client.connect();
try {
  const rows = (await client.query(`
    SELECT rp.id, rp.status, rp.granularity, to_char(rp.period_start,'YYYY-MM-DD') AS period_start, rp.amount, rp.mpesa_code,
           to_char(rp.requested_at AT TIME ZONE sh.timezone, 'YYYY-MM-DD HH24:MI') AS requested, sh.name AS shop,
           st.name AS owner, st.phone AS phone, rp.decided_by, rp.decision_note
      FROM report_purchase rp JOIN shop sh ON sh.id = rp.shop_id JOIN staff st ON st.id = rp.requested_by
     ${command === 'list' && args.all ? '' : command === 'list' ? "WHERE rp.status = 'pending'" : 'WHERE rp.id::text LIKE $1'}
     ORDER BY rp.requested_at`, command === 'list' ? [] : [`${String(idArg || '').toLowerCase()}%`])).rows;

  const show = (r) => `  ${r.id.slice(0, 8)}  ${r.status.padEnd(8)}  ${periodLabel(r.granularity, r.period_start).padEnd(16)}  KES ${Number(r.amount)}  code ${r.mpesa_code}  ${r.requested}\n            ${r.shop} - ${r.owner} (${r.phone})${r.decided_by ? `  [${r.decided_by}]` : ''}${r.decision_note ? `  note: ${r.decision_note}` : ''}`;

  if (command === 'list') {
    if (!rows.length) console.log(args.all ? 'No report payments yet.' : 'Nothing is waiting for approval.');
    else { console.log(args.all ? 'All report payments:' : 'Waiting for approval:'); rows.forEach(r => console.log(show(r))); }
  } else {
    if (!idArg || !/^[0-9a-f-]{4,36}$/i.test(idArg)) { console.error('Give the id (or its first characters) shown by "list".'); process.exit(1); }
    if (rows.length === 0) { console.error(`No payment starts with "${idArg}".`); process.exit(1); }
    if (rows.length > 1) { console.error(`"${idArg}" matches ${rows.length} payments; use more characters.`); process.exit(1); }
    const r = rows[0];
    const approve = command === 'approve';
    console.log(`${apply(approve)} this payment:`);
    console.log(show(r));
    if (!approve && !String(args.note || '').trim()) { console.error('\nSay why with --note "..." (the owner sees it).'); process.exit(1); }
    if (!args.apply) { console.log('\nDry run only. Add --apply to do it.'); }
    else {
      const res = (await client.query('SELECT sp_decide_report_purchase($1::uuid, $2::boolean, $3::text, $4::text) AS r',
        [r.id, approve, args.note || null, args.operator || 'operator'])).rows[0].r;
      console.log(`\nDone: ${res.status}.`);
    }
  }
} catch (e) {
  console.error(`\n${e.message}`);
  process.exitCode = 1;
} finally {
  await client.end();
}

function apply(approve) { return approve ? 'Approve' : 'Reject'; }

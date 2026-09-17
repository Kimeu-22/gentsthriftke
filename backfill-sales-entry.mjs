#!/usr/bin/env node
/* ---------------------------------------------------------------------------
 * Backfill real sales that were recorded in a shop's Excel "Sales Entry"
 * sheet instead of through the app, for the period after the shop started
 * using the app for stock (i.e. after import-excel.mjs last reconciled its
 * stock counts).
 *
 * Why this is a separate tool from import-excel.mjs rather than an option on
 * it: by the time this runs, the shop's stock counts already reflect these
 * sales having happened (the Inventory sheet's "Qty In Stock" is itself
 * calculated from Sales Entry). Recording these through the normal sale path
 * (sp_record_sale) would reduce stock a second time for the same sales. So
 * this inserts `sale` / `sale_line` / `payment` rows directly — enough for
 * the money side of the app (dashboard, P&L, debtors) to see them — and
 * deliberately never touches stock_movement.
 *
 * Preserves real partial payments: if a customer's "Amount Paid" total is
 * less than their order total, they show up as a real debtor, same as any
 * other partially-paid sale in the app.
 *
 * Usage:
 *   node backfill-sales-entry.mjs --file <path.xlsx> --shop <uuid> --since <YYYY-MM-DD> [--apply]
 *
 * Without --apply this only prints the plan (dry run). Safe to re-run:
 * an order already backfilled (same shop + date + customer, tagged with this
 * tool's note) is skipped rather than duplicated.
 * ------------------------------------------------------------------------- */

import { readFile } from 'node:fs/promises';
import XLSX from 'xlsx';
import pg from 'pg';

const BACKFILL_NOTE = 'Backfilled from Excel Sales Entry (owner recorded here before app adoption)';

function parseArgs(argv) {
  const out = { apply: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--apply') { out.apply = true; continue; }
    if (a.startsWith('--')) { out[a.slice(2)] = argv[i + 1]; i++; continue; }
  }
  return out;
}

const args = parseArgs(process.argv.slice(2));
if (!args.file || !args.shop || !args.since) {
  console.error('Usage: node backfill-sales-entry.mjs --file <path.xlsx> --shop <uuid> --since <YYYY-MM-DD> [--apply]');
  process.exit(1);
}
const since = new Date(`${args.since}T00:00:00.000Z`);
if (isNaN(since)) { console.error(`--since "${args.since}" is not a valid date`); process.exit(1); }

const ADMIN = process.env.ADMIN_DATABASE_URL || process.env.DATABASE_URL;
if (!ADMIN) {
  console.error('Set ADMIN_DATABASE_URL (or DATABASE_URL) to the database owner connection string.');
  process.exit(1);
}

// SheetJS's cellDates:true conversion introduces a spurious ~1-minute-before-midnight
// offset on plain date cells in this workbook (verified: the raw serial numbers are
// clean integers with no fractional/time component at all). Reading raw serials and
// converting them ourselves with the standard Excel-epoch formula (same one
// import-excel.mjs uses) avoids that bug entirely.
function excelSerialToDate(serial) {
  return new Date(Date.UTC(1899, 11, 30) + Math.round(serial) * 86400000);
}

const methodMap = m => {
  const t = String(m || '').toLowerCase();
  if (t.includes('cash')) return 'cash';
  if (t.includes('bank')) return 'bank';
  if (t.includes('mpesa')) return 'mpesa';
  return 'cash';
};

/* --------------------------------------------------------------- extract */

function extractOrdersSince(wb, since, warnings) {
  const rows = XLSX.utils.sheet_to_json(wb.Sheets['Sales Entry'], { header: 1, defval: null, raw: true });
  const headerIdx = rows.findIndex(r => String(r?.[0] ?? '').trim().toLowerCase() === 'date');
  if (headerIdx === -1) { warnings.push('Could not find the Sales Entry header row.'); return []; }

  const orders = [];
  let current = null;
  for (let i = headerIdx + 1; i < rows.length; i++) {
    const r = rows[i];
    if (!r) continue;
    const [dateRaw, , customer, item, price, qty, , cost, , , , method, paid, , , sameOrder] = r;
    if (typeof dateRaw !== 'number') continue;
    const date = excelSerialToDate(dateRaw);
    if (isNaN(date) || date < since) continue;
    if (!item) continue;

    const line = {
      item: String(item).trim(),
      price: Number(price) || 0,
      qty: Number(qty) || 0,
      cost: cost != null ? Number(cost) : null,
      paid: paid != null ? Number(paid) : 0,
      method,
    };
    const isContinuation = String(sameOrder || '').trim().toLowerCase() === 'y';
    if (isContinuation && current) {
      current.lines.push(line);
      current.paid += line.paid;
      if (line.method) current.method = line.method;
    } else {
      current = { date, customer: String(customer || '').trim(), lines: [line], paid: line.paid, method: line.method };
      orders.push(current);
    }
  }
  return orders;
}

/* --------------------------------------------------------------- main */

async function main() {
  const buf = await readFile(args.file);
  const wb = XLSX.read(buf, { type: 'buffer' }); // no cellDates — see excelSerialToDate

  const warnings = [];
  const orders = extractOrdersSince(wb, since, warnings);

  const client = new pg.Client({ connectionString: ADMIN, ssl: { rejectUnauthorized: false } });
  await client.connect();

  try {
    const shopRes = await client.query(`SELECT id, name FROM shop WHERE id = $1`, [args.shop]);
    if (!shopRes.rows.length) throw new Error(`No shop found with id ${args.shop}`);
    const ownerRes = await client.query(
      `SELECT id, name FROM staff WHERE shop_id = $1 AND role = 'owner' ORDER BY created_at LIMIT 1`, [args.shop]);
    if (!ownerRes.rows.length) throw new Error(`Shop ${args.shop} has no owner staff row to attribute the backfill to.`);
    const ownerId = ownerRes.rows[0].id;

    const productRes = await client.query(`SELECT id, name FROM product WHERE shop_id = $1`, [args.shop]);
    const productByName = new Map(productRes.rows.map(p => [p.name.toLowerCase(), p.id]));

    const plan = [];
    let totalRevenue = 0, totalCost = 0, totalPaid = 0, alreadyDone = 0;
    for (const o of orders) {
      const orderTotal = o.lines.reduce((s, l) => s + l.price * l.qty, 0);
      const orderCost = o.lines.reduce((s, l) => s + (l.cost ?? 0) * l.qty, 0);
      const balance = orderTotal - o.paid;
      const unresolved = o.lines.filter(l => !productByName.has(l.item.toLowerCase()));

      const existing = await client.query(
        `SELECT id FROM sale WHERE shop_id = $1 AND occurred_at = $2
           AND customer_name IS NOT DISTINCT FROM $3 AND note = $4`,
        [args.shop, o.date.toISOString(), o.customer || null, BACKFILL_NOTE]);
      const skip = existing.rows.length > 0;
      if (skip) alreadyDone++;
      else { totalRevenue += orderTotal; totalCost += orderCost; totalPaid += o.paid; }

      plan.push({ ...o, orderTotal, orderCost, balance, unresolved, skip });
    }

    console.log(`Shop: ${shopRes.rows[0].name} (${args.shop})`);
    console.log(`Owner: ${ownerRes.rows[0].name}`);
    console.log(`Orders found since ${args.since}: ${plan.length} (${alreadyDone} already backfilled, will skip)\n`);
    for (const o of plan) {
      const dateStr = o.date.toISOString().slice(0, 10);
      const tag = o.skip ? '[already backfilled]' : o.balance > 0 ? `BALANCE ${o.balance}` : 'paid in full';
      console.log(`${dateStr}  ${o.customer.padEnd(14)} KES ${String(o.orderTotal).padStart(6)}  paid ${String(o.paid).padStart(6)}  ${tag}  [${o.method}]`);
      for (const l of o.lines) console.log(`    - ${l.item} x${l.qty} @ ${l.price} (cost ${l.cost ?? 'MISSING'})`);
      if (o.unresolved.length) console.log(`    !! UNRESOLVED PRODUCT NAME: ${o.unresolved.map(l => l.item).join(', ')}`);
    }
    console.log(`\nTo backfill: revenue=${totalRevenue} cost=${totalCost} profit=${totalRevenue - totalCost} paid=${totalPaid} outstanding=${totalRevenue - totalPaid}`);
    if (warnings.length) { console.log(`\nWarnings:`); for (const w of warnings) console.log(`  - ${w}`); }

    const toInsert = plan.filter(o => !o.skip);
    if (toInsert.some(o => o.unresolved.length)) {
      console.log('\nABORTING: unresolved product names above must be fixed (matching Inventory item names) before this can run.');
      process.exitCode = 1;
      return;
    }

    if (!args.apply) {
      console.log('\nDRY RUN — nothing written. Re-run with --apply to commit.');
      return;
    }
    if (!toInsert.length) {
      console.log('\nNothing new to backfill.');
      return;
    }

    await client.query('BEGIN');
    for (const o of toInsert) {
      const occurredAt = o.date.toISOString();
      const saleRes = await client.query(
        `INSERT INTO sale (client_uuid, staff_id, shop_id, customer_name, occurred_at, status, note)
         VALUES (gen_random_uuid(), $1, $2, $3, $4, 'complete', $5)
         RETURNING id`,
        [ownerId, args.shop, o.customer || null, occurredAt, BACKFILL_NOTE]);
      const saleId = saleRes.rows[0].id;

      for (const l of o.lines) {
        const productId = productByName.get(l.item.toLowerCase());
        await client.query(
          `INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost) VALUES ($1,$2,$3,$4,$5)`,
          [saleId, productId, l.qty, l.price, l.cost ?? 0]);
      }

      if (o.paid > 0) {
        await client.query(
          `INSERT INTO payment (sale_id, client_uuid, method, amount, received_at, staff_id, shop_id)
           VALUES ($1, gen_random_uuid(), $2, $3, $4, $5, $6)`,
          [saleId, methodMap(o.method), o.paid, occurredAt, ownerId, args.shop]);
      }
      console.log(`inserted sale ${saleId} for ${o.customer} (${occurredAt.slice(0, 10)})`);
    }
    await client.query('COMMIT');
    console.log(`\nAPPLIED. ${toInsert.length} historical sales backfilled. No stock_movement rows were created — stock already reflected these.`);
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    console.error(`\nFailed: ${e.message}`);
    process.exitCode = 1;
  } finally {
    await client.end();
  }
}

main();

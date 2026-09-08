#!/usr/bin/env node
/* ---------------------------------------------------------------------------
 * Import a shop's existing Excel workbook (the GentsThriftKe-style sheet:
 * Inventory / Bills / Price List / ...) into the database as a starting
 * position: current products, current stock levels, current unpaid bills.
 *
 * This deliberately does NOT replay historical Sales Entry / Stock In rows.
 * Reconstructing full history from a workbook that this whole system exists
 * to replace (see 01_schema.sql's own notes on the bugs that caused) would
 * import the same inaccuracies it's meant to fix. Instead each product gets
 * ONE 'opening_balance' stock movement for its current on-hand quantity at
 * its current average cost — an honest, accurate starting line, going
 * forward. Past sales, if wanted, stay in the old workbook as an archive.
 *
 * Usage:
 *   node import-excel.mjs --file <path.xlsx> --shop <existing-shop-uuid> [--apply]
 *   node import-excel.mjs --file <path.xlsx> --new-shop "Shop Name" \
 *        --owner-name "Name" --owner-phone "2547..." --owner-pin "1234" [--apply]
 *
 * Without --apply this only prints what it would do (dry run). Safe to run
 * repeatedly: existing products (matched by name, case-insensitive) get
 * their price/category updated but are never re-stocked by a second run.
 * ------------------------------------------------------------------------- */

import { readFile } from 'node:fs/promises';
import XLSX from 'xlsx';
import pg from 'pg';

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

if (!args.file) {
  console.error('Usage: node import-excel.mjs --file <path.xlsx> (--shop <uuid> | --new-shop "Name" --owner-name .. --owner-phone .. --owner-pin ..) [--apply]');
  process.exit(1);
}
if (!args.shop && !args['new-shop']) {
  console.error('Provide either --shop <existing-shop-uuid> or --new-shop "Name" (with --owner-name/--owner-phone/--owner-pin).');
  process.exit(1);
}

const ADMIN = process.env.ADMIN_DATABASE_URL || process.env.DATABASE_URL;
if (!ADMIN) {
  console.error('Set ADMIN_DATABASE_URL (or DATABASE_URL) to the database owner connection string.');
  process.exit(1);
}

/* --------------------------------------------------------------- parsing */

const MONTHS = { jan:0, feb:1, mar:2, apr:3, may:4, jun:5, jul:6, aug:7, sep:8, oct:9, nov:10, dec:11 };

function toNumber(v) {
  if (v === null || v === undefined || v === '') return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}

function toText(v) {
  if (v === null || v === undefined) return '';
  return String(v).trim();
}

// Handles a genuine JS Date (from cellDates:true), an Excel serial number
// (a spreadsheet cell typed as a number but meant as a date), or a few
// common text formats this workbook actually uses ("Aug-26", "2026-08-05",
// "20/8/2026"). Returns null rather than throwing on anything else — a bad
// date in one row should never abort the whole import.
function parseFlexibleDate(v) {
  if (v === null || v === undefined || v === '') return null;
  if (v instanceof Date && !isNaN(v)) return v;
  if (typeof v === 'number') {
    const ms = Math.round((v - 25569) * 86400 * 1000); // Excel 1900 system -> Unix epoch
    const d = new Date(ms);
    return isNaN(d) ? null : d;
  }
  const s = String(v).trim();
  let m = /^([A-Za-z]{3})-(\d{2,4})$/.exec(s);           // "Aug-26" / "Aug-2026"
  if (m) {
    const mon = MONTHS[m[1].toLowerCase()];
    if (mon === undefined) return null;
    const year = m[2].length === 2 ? 2000 + Number(m[2]) : Number(m[2]);
    return new Date(Date.UTC(year, mon, 1));
  }
  m = /^(\d{1,2})\/(\d{1,2})\/(\d{4})$/.exec(s);          // "20/8/2026" (d/m/y)
  if (m) return new Date(Date.UTC(Number(m[3]), Number(m[2]) - 1, Number(m[1])));
  const d = new Date(s);                                  // "2026-08-05" and similar ISO-ish forms
  return isNaN(d) ? null : d;
}

function isoDate(d) {
  return d.toISOString().slice(0, 10);
}

function monthStart(d) {
  return new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), 1));
}

function findCol(header, ...needles) {
  const idx = header.findIndex(h => {
    const t = toText(h).toLowerCase();
    return needles.some(n => t.includes(n));
  });
  return idx;
}

function readSheetRows(wb, sheetName) {
  const sheet = wb.Sheets[sheetName];
  if (!sheet) return null;
  return XLSX.utils.sheet_to_json(sheet, { header: 1, defval: null, raw: true });
}

/* --------------------------------------------------------------- extract */

function extractProducts(wb, warnings) {
  const rows = readSheetRows(wb, 'Inventory');
  if (!rows) { warnings.push('No "Inventory" sheet found — no products imported.'); return []; }

  const headerIdx = rows.findIndex(r => toText(r?.[0]).toLowerCase() === 'item id');
  if (headerIdx === -1) { warnings.push('Could not find the Inventory header row — no products imported.'); return []; }
  const header = rows[headerIdx];

  const col = {
    name: findCol(header, 'item name'),
    category: findCol(header, 'category'),
    cost: findCol(header, 'avg cost', 'cost price'),
    price: findCol(header, 'selling price', 'sell price'),
    qty: findCol(header, 'qty in stock', 'in stock'),
  };
  if (col.name === -1 || col.price === -1) {
    warnings.push('Inventory sheet is missing an "Item Name" or "Selling Price" column — no products imported.');
    return [];
  }

  const byName = new Map();
  for (let i = headerIdx + 1; i < rows.length; i++) {
    const row = rows[i];
    if (!row) continue;
    const name = toText(row[col.name]);
    if (!name) continue; // blank template row, or a stray non-text cell
    const price = toNumber(row[col.price]);
    if (price === null) { warnings.push(`Row ${i + 1}: "${name}" has no valid selling price — skipped.`); continue; }
    const category = col.category !== -1 ? toText(row[col.category]) || 'Other' : 'Other';
    const cost = col.cost !== -1 ? toNumber(row[col.cost]) : null;
    const qty = col.qty !== -1 ? Math.max(0, Math.round(toNumber(row[col.qty]) || 0)) : 0;

    const key = name.toLowerCase();
    if (byName.has(key)) {
      const existing = byName.get(key);
      warnings.push(`Duplicate item "${name}" in Inventory — quantities combined, using the later row's price/cost.`);
      const totalQty = existing.qty + qty;
      existing.cost = totalQty > 0 ? ((existing.cost || 0) * existing.qty + (cost || 0) * qty) / totalQty : (cost ?? existing.cost);
      existing.qty = totalQty;
      existing.price = price;
      existing.category = category;
    } else {
      byName.set(key, { name, category, price, cost, qty });
    }
  }
  return [...byName.values()];
}

function extractUnpaidBills(wb, warnings) {
  const rows = readSheetRows(wb, 'Bills');
  if (!rows) return [];

  const headerIdx = rows.findIndex(r => toText(r?.[0]).toLowerCase() === 'month');
  if (headerIdx === -1) { warnings.push('Could not find the Bills header row — no bills imported.'); return []; }
  const header = rows[headerIdx];

  const col = {
    month: findCol(header, 'month'),
    name: findCol(header, 'bill name'),
    amount: findCol(header, 'amount'),
    due: findCol(header, 'due date'),
    status: findCol(header, 'status'),
  };
  if (col.name === -1 || col.amount === -1 || col.status === -1) {
    warnings.push('Bills sheet is missing a required column — no bills imported.');
    return [];
  }

  const bills = [];
  for (let i = headerIdx + 1; i < rows.length; i++) {
    const row = rows[i];
    if (!row) continue;
    const name = toText(row[col.name]);
    const status = toText(row[col.status]).toLowerCase();
    if (!name || status !== 'unpaid') continue;
    const amount = toNumber(row[col.amount]);
    if (amount === null) { warnings.push(`Row ${i + 1}: bill "${name}" has no valid amount — skipped.`); continue; }

    const monthRaw = col.month !== -1 ? row[col.month] : null;
    const period = parseFlexibleDate(monthRaw);
    if (!period) { warnings.push(`Row ${i + 1}: bill "${name}" has no readable month — skipped.`); continue; }

    const dueRaw = col.due !== -1 ? row[col.due] : null;
    const due = parseFlexibleDate(dueRaw) || monthStart(period);

    bills.push({ name, amount, period: monthStart(period), due });
  }
  return bills;
}

/* --------------------------------------------------------------- main */

async function main() {
  const buf = await readFile(args.file);
  const wb = XLSX.read(buf, { type: 'buffer', cellDates: true });

  const warnings = [];
  const products = extractProducts(wb, warnings);
  const bills = extractUnpaidBills(wb, warnings);

  const client = new pg.Client({ connectionString: ADMIN, ssl: { rejectUnauthorized: false } });
  await client.connect();

  try {
    await client.query('BEGIN');

    let shopId = args.shop;
    let ownerStaffId;

    if (args['new-shop']) {
      if (!args['owner-name'] || !args['owner-phone'] || !args['owner-pin']) {
        throw new Error('--new-shop requires --owner-name, --owner-phone and --owner-pin');
      }
      const shopRes = await client.query(
        `INSERT INTO shop (name) VALUES ($1) RETURNING id`, [args['new-shop']]);
      shopId = shopRes.rows[0].id;
      const ownerRes = await client.query(
        `INSERT INTO staff (name, phone, role, pin_hash, shop_id)
         VALUES ($1,$2,'owner',crypt($3, gen_salt('bf')),$4) RETURNING id`,
        [args['owner-name'], args['owner-phone'], args['owner-pin'], shopId]);
      ownerStaffId = ownerRes.rows[0].id;
      console.log(`Created shop "${args['new-shop']}" (${shopId}) with owner ${args['owner-name']} / ${args['owner-phone']}.`);
    } else {
      const shopRes = await client.query(`SELECT id, name FROM shop WHERE id = $1`, [shopId]);
      if (!shopRes.rows.length) throw new Error(`No shop found with id ${shopId}`);
      const ownerRes = await client.query(
        `SELECT id FROM staff WHERE shop_id = $1 AND role = 'owner' ORDER BY created_at LIMIT 1`, [shopId]);
      if (!ownerRes.rows.length) throw new Error(`Shop ${shopId} has no owner staff row to attribute the import to.`);
      ownerStaffId = ownerRes.rows[0].id;
      console.log(`Importing into existing shop "${shopRes.rows[0].name}" (${shopId}).`);
    }

    // Attribute the audit trail to the shop's owner, same as a real session would.
    await client.query('SELECT set_config($1, $2, true)', ['app.staff_id', ownerStaffId]);

    let created = 0, updated = 0, unchanged = 0, stocked = 0, openingValue = 0, adjusted = 0;
    const diffs = [];
    for (const p of products) {
      const existing = await client.query(
        `SELECT id, category, sell_price FROM product WHERE shop_id = $1 AND lower(name) = lower($2)`,
        [shopId, p.name]);

      let productId;
      if (existing.rows.length) {
        productId = existing.rows[0].id;
        const priceChanged = Number(existing.rows[0].sell_price) !== p.price;
        const categoryChanged = existing.rows[0].category !== p.category;
        if (priceChanged || categoryChanged) {
          await client.query(`UPDATE product SET category = $2, sell_price = $3 WHERE id = $1`,
            [productId, p.category, p.price]);
          updated++;
        } else {
          unchanged++;
        }

        const onHandRes = await client.query(`SELECT fn_on_hand($1) AS on_hand`, [productId]);
        const currentOnHand = Number(onHandRes.rows[0].on_hand);
        const delta = p.qty - currentOnHand;
        if (delta !== 0) {
          const cost = delta > 0 ? (p.cost ?? 0) : null;
          if (delta > 0 && p.cost === null) warnings.push(`"${p.name}": stock increased by the import but no cost price was given — recorded at KES 0 cost.`);
          await client.query(
            `INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id, note)
             VALUES ($1,$2,$3,'count_adjust',$4,$5,'Reconciled to Excel count on import')`,
            [productId, delta, cost, ownerStaffId, shopId]);
          adjusted++;
          diffs.push(`"${p.name}": on hand ${currentOnHand} -> ${p.qty} (${delta > 0 ? '+' : ''}${delta})${priceChanged ? `, price KES ${existing.rows[0].sell_price} -> ${p.price}` : ''}`);
        } else if (priceChanged) {
          diffs.push(`"${p.name}": price KES ${existing.rows[0].sell_price} -> ${p.price} (stock already matched, ${currentOnHand} on hand)`);
        }
      } else {
        const inserted = await client.query(
          `INSERT INTO product (shop_id, name, category, sell_price) VALUES ($1,$2,$3,$4) RETURNING id`,
          [shopId, p.name, p.category, p.price]);
        productId = inserted.rows[0].id;
        created++;

        if (p.qty > 0) {
          const cost = p.cost ?? 0;
          if (p.cost === null) warnings.push(`"${p.name}": no cost price given, opening stock recorded at KES 0 cost — fix this in Stock later.`);
          await client.query(
            `INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, staff_id, shop_id, note)
             VALUES ($1,$2,$3,'opening_balance',$4,$5,'Imported from Excel')`,
            [productId, p.qty, cost, ownerStaffId, shopId]);
          stocked += p.qty;
          openingValue += p.qty * cost;
        }
        diffs.push(`"${p.name}": NEW product, ${p.qty} on hand at KES ${p.price}`);
      }
    }

    let billsCreated = 0;
    for (const b of bills) {
      const res = await client.query(
        `INSERT INTO bill (shop_id, period, name, amount, due_date)
         VALUES ($1,$2,$3,$4,$5)
         ON CONFLICT (shop_id, period, lower(name)) DO NOTHING
         RETURNING id`,
        [shopId, isoDate(b.period), b.name, b.amount, isoDate(b.due)]);
      if (res.rows.length) billsCreated++;
    }

    console.log(`\nProducts: ${created} new, ${updated} price/category updated, ${unchanged} already matched, ${adjusted} stock counts reconciled.`);
    console.log(`New opening stock: ${stocked} units, KES ${openingValue.toLocaleString()} at cost.`);
    console.log(`Unpaid bills imported: ${billsCreated} of ${bills.length} found.`);
    if (diffs.length) {
      console.log(`\nChanges (${diffs.length}):`);
      for (const d of diffs) console.log(`  - ${d}`);
    }
    if (warnings.length) {
      console.log(`\nWarnings (${warnings.length}):`);
      for (const w of warnings) console.log(`  - ${w}`);
    }

    if (args.apply) {
      await client.query('COMMIT');
      console.log('\nAPPLIED. This is now live in the database.');
    } else {
      await client.query('ROLLBACK');
      console.log('\nDRY RUN — nothing was written. Re-run with --apply to commit.');
    }
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    console.error(`\nFailed: ${e.message}`);
    process.exitCode = 1;
  } finally {
    await client.end();
  }
}

main();

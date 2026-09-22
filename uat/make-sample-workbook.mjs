#!/usr/bin/env node
/* Writes uat/samples/sample-shop-inventory.xlsx: an invented shop's workbook in the
 * layout import-excel.mjs reads (Inventory + Bills sheets), for rehearsing onboarding
 * in UAT. Re-run to regenerate:  node uat/make-sample-workbook.mjs */
import XLSX from 'xlsx';
import { mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const out = join(dirname(fileURLToPath(import.meta.url)), 'samples', 'sample-shop-inventory.xlsx');
mkdirSync(dirname(out), { recursive: true });

const inventory = [
  ['Sample Mitumba Shop: stock sheet (invented data for UAT onboarding practice)'],
  [],
  ['Item ID', 'Item Name', 'Category', 'Avg Cost', 'Selling Price', 'Qty In Stock'],
  ['S-001', 'Office Trousers', 'Official', 500, 900, 24],
  ['S-002', 'White Shirts', 'Shirts', 350, 750, 30],
  ['S-003', 'Check Shirts', 'Shirts', 380, 800, 18],
  ['S-004', 'Blue Jeans', 'Casual', 800, 1400, 20],
  ['S-005', 'Hoodies', 'Knitwear', 700, 1300, 12],
  ['S-006', 'Bomber Jackets', 'Jackets', 1100, 2000, 6],
  ['S-007', 'Leather Belts', 'Accessories', 150, 400, 25],
  ['S-008', 'Sneakers', 'Shoes', 900, 1700, 9],
  ['S-009', 'Polo T-Shirts', 'Casual', 220, 550, 40],
  ['S-010', 'Blue Jeans', 'Casual', 820, 1400, 4],        // duplicate row: the importer combines it and warns
  ['S-011', 'Gift Wrap', 'Other', null, 'free', 10],     // bad price: the importer skips it and warns
];
const bills = [
  ['Bills'],
  [],
  ['Month', 'Bill Name', 'Amount', 'Due Date', 'Status'],
  ['Sep-26', 'Shop Rent', 18000, '2026-10-05', 'Unpaid'],
  ['Sep-26', 'Electricity (KPLC)', 700, '2026-09-10', 'Paid'],
  ['Sep-26', 'Security', 500, '2026-10-01', 'Unpaid'],
];
const wb = XLSX.utils.book_new();
XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet(inventory), 'Inventory');
XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet(bills), 'Bills');
XLSX.writeFile(wb, out);
console.log(`wrote ${out}`);

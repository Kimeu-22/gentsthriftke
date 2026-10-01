#!/usr/bin/env node
/* ---------------------------------------------------------------------------
 * UAT acceptance suite: runs against a UAT server built by uat/build-db.mjs.
 *
 *   node uat/smoke-test.mjs --api https://gentsthriftke-uat.onrender.com
 *   UAT_OPERATOR_KEY=... node uat/smoke-test.mjs --api http://127.0.0.1:3100
 *
 * It signs in with the demo accounts from uat/sql/demo_seed.sql and WRITES test
 * data: one sale and its void in the demo shop, and products, staff, bills and
 * settings changes in the Sandbox shop. That is what UAT is for, but run
 * `npm run uat:db:reset` afterwards if you want the demo pristine for a client.
 *
 * It refuses to run unless the server says it is UAT (GET /health -> env: "uat"),
 * so it can never be pointed at the live shop by mistake.
 *
 * Areas: environment marking, sign-in, roles, shop isolation, the day's main
 * flows (shift, sale, idempotent replay, void, reports, paywall, operator),
 * owner housekeeping, input validation, and a basic latency check.
 * ------------------------------------------------------------------------- */

import { randomUUID } from 'node:crypto';

const argApi = process.argv.indexOf('--api');
const API = (argApi > -1 ? process.argv[argApi + 1] : process.env.API || 'http://127.0.0.1:3100').replace(/\/$/, '');
const OPERATOR_KEY = process.env.UAT_OPERATOR_KEY || '';

const DEMO = {
  owner:     { phone: '254700000101', pin: '1234' },
  att:       { phone: '254700000102', pin: '5678' },
  former:    { phone: '254700000109', pin: '9999' },
  sbOwner:   { phone: '254700000201', pin: '1111' },
  sbAtt:     { phone: '254700000202', pin: '2222' },
};

let pass = 0, fail = 0;
const failures = [];
function check(label, ok, detail = '') {
  if (ok) { pass++; console.log(`PASS  ${label}`); }
  else { fail++; failures.push(label); console.log(`FAIL  ${label}${detail ? `  (${detail})` : ''}`); }
}
const section = t => console.log(`\n=== ${t} ===`);

async function call(method, path, { token, body, headers = {} } = {}) {
  const h = { ...headers };
  if (token) h.authorization = `Bearer ${token}`;
  if (body !== undefined) h['content-type'] = 'application/json';
  const res = await fetch(API + path, { method, headers: h, body: body !== undefined ? JSON.stringify(body) : undefined });
  const text = await res.text();
  let json = null; try { json = JSON.parse(text); } catch { /* html or text */ }
  return { status: res.status, json, text, headers: res.headers };
}
const login = async who => (await call('POST', '/auth/login', { body: who })).json?.token;
const sync = (token, operations) => call('POST', '/sync', { token, body: { operations } });

/* -------------------------------------------------------------- guard */
const health = await call('GET', '/health').catch(e => ({ status: 0, text: e.message }));
if (health.status !== 200 || health.json?.env !== 'uat') {
  console.error(`\nRefusing to run: ${API}/health did not answer as UAT (got ${health.status} ${health.text?.slice(0, 120)}).`);
  console.error('This suite writes data and must only ever run against a UAT server.\n');
  process.exit(2);
}
console.log(`Testing UAT at ${API}`);

/* -------------------------------------------------------------- 1. environment marking */
section('1. The environment says it is UAT');
{
  check('/health reports env "uat"', health.json.env === 'uat');
  const page = await call('GET', '/');
  check('sign-in page is served', page.status === 200 && page.text.includes('id="login-form"'));
  check('page title carries the UAT label', /<title>\[[^\]]+\] GentsThriftKe/.test(page.text));
  check('page shows the UAT strip', page.text.includes('class="uat-strip"'));
  check('page asks search engines not to index', page.text.includes('<meta name="robots" content="noindex, nofollow">'));
  check('demo sign-in buttons are offered', page.text.includes('data-uat-phone='));
  check('X-Environment: uat header', page.headers.get('x-environment') === 'uat');
  check('X-Robots-Tag header', /noindex/.test(page.headers.get('x-robots-tag') || ''));
  const robots = await call('GET', '/robots.txt');
  check('robots.txt disallows everything', robots.status === 200 && robots.text.includes('Disallow: /'));
  const op = await call('GET', '/operator');
  check('operator page shows the UAT strip', op.status === 200 && op.text.includes('class="uat-strip"'));
  const sjs = await call('GET', '/sync.js');
  check('sync.js is served unchanged (no banner injected into scripts)', sjs.status === 200 && !sjs.text.includes('uat-strip'));
}

/* -------------------------------------------------------------- 2. sign-in */
section('2. Sign-in');
// A failed sign-in here could be missing demo data (401, "Wrong phone or PIN") or a real
// server error (500) that a bare !!token check can't tell apart. Print what actually came
// back so the cause is visible in this step's own log, not only in the separate server log.
async function signIn(label, who) {
  const res = await call('POST', '/auth/login', { body: who });
  const detail = res.json?.token ? '' : `status ${res.status}, body ${res.text.slice(0, 200)}`;
  check(label, !!res.json?.token, detail);
  return res.json?.token;
}
const owner = await signIn('demo owner signs in', DEMO.owner);
const att = await signIn('demo attendant signs in', DEMO.att);
const sbOwner = await signIn('sandbox owner signs in', DEMO.sbOwner);
const sbAtt = await signIn('sandbox attendant signs in', DEMO.sbAtt);
if (!owner || !att || !sbOwner || !sbAtt) {
  console.error('\nDemo sign-ins failed. Was the database built with uat/build-db.mjs (with demo data)?');
  process.exit(1);
}
check('wrong PIN is refused (401)', (await call('POST', '/auth/login', { body: { ...DEMO.owner, pin: '0000' } })).status === 401);
// GT-UAT-003: the right phone+PIN for a deactivated account now says why (403), not a
// generic 401 -- was 401 before this fix, updated deliberately, not loosened.
const formerLogin = await call('POST', '/auth/login', { body: DEMO.former });
check('deactivated former attendant cannot sign in, and is told why (403)',
  formerLogin.status === 403 && formerLogin.json?.error === 'You are no longer an attendant at this shop',
  `got ${formerLogin.status} ${formerLogin.text.slice(0, 120)}`);
check('missing phone/PIN is refused (400)', (await call('POST', '/auth/login', { body: { phone: DEMO.owner.phone } })).status === 400);
check('no token is refused (401)', (await call('GET', '/catalogue')).status === 401);
check('forged token is refused (401)', (await call('GET', '/catalogue', { token: 'eyJhbGciOiJIUzI1NiJ9.e30.bad' })).status === 401);
{
  const probe = { phone: `2547${String(Date.now()).slice(-8)}`, pin: '0000' };  // a number no demo account uses
  let last = 0;
  for (let i = 0; i < 6; i++) last = (await call('POST', '/auth/login', { body: probe })).status;
  check('six wrong PINs on one phone lock it out (429)', last === 429, `last status ${last}`);
}

/* -------------------------------------------------------------- 3. roles */
section('3. What the attendant may and may not do');
for (const [label, method, path, body] of [
  ['dashboard', 'GET', '/dashboard'],
  ['shift report', 'GET', '/shifts'],
  ['day summary', 'GET', '/day/summary'],
  ['reports', 'GET', '/reports?granularity=week'],
  ['team list', 'GET', '/staff'],
  ['shop settings', 'GET', '/shop/settings'],
  ['add a product', 'POST', '/products', { name: 'Should not exist', sell_price: 10 }],
  ['add a bill', 'POST', '/bills', { name: 'X', amount: 1, due_date: '2030-01-01' }],
]) {
  const r = await call(method, path, { token: att, body });
  check(`attendant refused: ${label} (403)`, r.status === 403, `got ${r.status}`);
}
const attCat = await call('GET', '/catalogue', { token: att });
const ownCat = await call('GET', '/catalogue', { token: owner });
check('attendant catalogue has no cost prices', attCat.status === 200 && !attCat.text.includes('avg_cost'));
check('owner catalogue has cost prices', ownCat.status === 200 && ownCat.text.includes('avg_cost'));
const products = ownCat.json?.products || [];
check('demo catalogue is populated (20+ products)', products.length >= 20, `${products.length}`);

/* -------------------------------------------------------------- 4. shop isolation */
section('4. Two shops never see each other');
const sbCat = await call('GET', '/catalogue', { token: sbOwner });
const sbNames = (sbCat.json?.products || []).map(p => p.name);
check('sandbox sees only its own products', sbNames.length > 0 && sbNames.every(n => n.startsWith('Practice')), sbNames.join(', '));
check('demo shop sees none of the sandbox products', !products.some(p => p.name.startsWith('Practice')));
const demoProduct = products.find(p => Number(p.on_hand) >= 6) || products[0];
const cross = await call('PATCH', `/products/${demoProduct.product_id}/price`, { token: sbOwner, body: { sell_price: 1 } });
check('sandbox owner cannot re-price a demo-shop product (404)', cross.status === 404, `got ${cross.status}`);
const manage = await call('GET', '/products', { token: owner });
const managed = (manage.json?.products || []).find(p => p.id === demoProduct.product_id);
check('Manage products lists each price', manage.status === 200 && Number(managed?.sell_price) === Number(demoProduct.sell_price), JSON.stringify(managed));
check('an attendant cannot re-price a product (403)', (await call('PATCH', `/products/${demoProduct.product_id}/price`, { token: att, body: { sell_price: 1 } })).status === 403);
const newPrice = Number(demoProduct.sell_price) + 50;
const repriced = await call('PATCH', `/products/${demoProduct.product_id}/price`, { token: owner, body: { sell_price: newPrice } });
const seenAt = (await call('GET', '/catalogue', { token: att })).json?.products?.find(p => p.product_id === demoProduct.product_id);
check('owner changes a price and the catalogue shows it', repriced.status === 200 && Number(seenAt?.sell_price) === newPrice, `got ${repriced.status}, catalogue ${seenAt?.sell_price}`);
await call('PATCH', `/products/${demoProduct.product_id}/price`, { token: owner, body: { sell_price: Number(demoProduct.sell_price) } });
const sbStaff = await call('GET', '/staff', { token: sbOwner });
check('sandbox team list shows only sandbox staff', (sbStaff.json?.staff || []).every(s => s.name.startsWith('Sandbox')));
const crossSale = await sync(sbAtt, [{ type: 'sale', client_uuid: randomUUID(),
  lines: [{ product_id: demoProduct.product_id, qty: 1, unit_price: 1 }], payments: [] }]);
check('sandbox attendant cannot sell a demo-shop product', crossSale.json?.results?.[0]?.ok === false);

/* -------------------------------------------------------------- 5. main flows */
section('5. A day in the demo shop');
let cur = await call('GET', '/shifts/current', { token: att });
if (cur.json && !cur.json.open) {
  const opened = await call('POST', '/shifts/open', { token: att, body: { opening_float: 2000 } });
  check('attendant opens a shift', opened.status === 200, `got ${opened.status}`);
  cur = await call('GET', '/shifts/current', { token: att });
}
check('attendant has an open shift', cur.json?.open === true);
check('a second shift cannot be opened (409)', (await call('POST', '/shifts/open', { token: att, body: { opening_float: 0 } })).status === 409);

const saleUuid = randomUUID();
const price = Number(demoProduct.sell_price);
const saleOp = { type: 'sale', client_uuid: saleUuid, customer_name: 'UAT Test Customer',
  lines: [{ product_id: demoProduct.product_id, qty: 1, unit_price: price }],
  payments: [{ client_uuid: randomUUID(), method: 'cash', amount: price }] };
const s1 = await sync(att, [saleOp]);
const saleId = s1.json?.results?.[0]?.sale_id;
check('attendant records a cash sale', !!saleId, JSON.stringify(s1.json?.results?.[0]));
const s2 = await sync(att, [saleOp]);
check('replaying the same queued sale does not duplicate it', s2.json?.results?.[0]?.sale_id === saleId);
const after = (await call('GET', '/catalogue', { token: owner })).json.products.find(p => p.product_id === demoProduct.product_id);
check('stock went down by exactly one', Number(after.on_hand) === Number(demoProduct.on_hand) - 1, `${demoProduct.on_hand} -> ${after.on_hand}`);
const over = await sync(att, [{ type: 'sale', client_uuid: randomUUID(),
  lines: [{ product_id: demoProduct.product_id, qty: 99999, unit_price: price }], payments: [] }]);
check('overselling is refused with a reason', over.json?.results?.[0]?.ok === false && /left in stock/i.test(over.json.results[0].error || ''));

// GT-SEC-001: a tampered unit_price no longer changes what's recorded -- the server
// always uses the catalogue price (sale_price_check.sql), never the client's value.
const tamperedUuid = randomUUID();
const tampered = await sync(att, [{ type: 'sale', client_uuid: tamperedUuid,
  lines: [{ product_id: demoProduct.product_id, qty: 1, unit_price: 1 }], payments: [] }]);
const tamperedId = tampered.json?.results?.[0]?.sale_id;
check('a sale with a tampered low unit_price still succeeds', !!tamperedId, JSON.stringify(tampered.json?.results?.[0]));
const tamperedRow = (await call('GET', '/day/sales', { token: owner })).json?.rows?.find(r => r.sale_id === tamperedId);
check('but it is recorded at the real catalogue price, not the tampered one', Number(tamperedRow?.total) === price, `recorded ${tamperedRow?.total}, catalogue ${price}`);

// GT-SEC-002: an attendant's occurred_at is bounded to -72h/+15min of now
// (sale_date_bound.sql). An owner is never bounded (unchanged).
const attBackdated = await sync(att, [{ type: 'sale', client_uuid: randomUUID(),
  lines: [{ product_id: demoProduct.product_id, qty: 1, unit_price: price }], payments: [],
  occurred_at: new Date(Date.now() - 90 * 86400000).toISOString() }]);
check('an attendant backdating a sale 90 days is refused', attBackdated.json?.results?.[0]?.ok === false, JSON.stringify(attBackdated.json?.results?.[0]));
const attForwardDated = await sync(att, [{ type: 'sale', client_uuid: randomUUID(),
  lines: [{ product_id: demoProduct.product_id, qty: 1, unit_price: price }], payments: [],
  occurred_at: new Date(Date.now() + 7 * 86400000).toISOString() }]);
check('an attendant forward-dating a sale 7 days is refused', attForwardDated.json?.results?.[0]?.ok === false, JSON.stringify(attForwardDated.json?.results?.[0]));
const attWithinWindow = await sync(att, [{ type: 'sale', client_uuid: randomUUID(),
  lines: [{ product_id: demoProduct.product_id, qty: 1, unit_price: price }], payments: [],
  occurred_at: new Date(Date.now() - 60 * 60000).toISOString() }]);
check('an attendant recording a sale from an hour ago still succeeds', attWithinWindow.json?.results?.[0]?.ok === true, JSON.stringify(attWithinWindow.json?.results?.[0]));
const ownerBackdated = await sync(owner, [{ type: 'sale', client_uuid: randomUUID(),
  lines: [{ product_id: demoProduct.product_id, qty: 1, unit_price: price }], payments: [],
  occurred_at: new Date(Date.now() - 90 * 86400000).toISOString() }]);
check('an owner backdating a sale 90 days still succeeds (owners are never date-bounded)', ownerBackdated.json?.results?.[0]?.ok === true, JSON.stringify(ownerBackdated.json?.results?.[0]));

const mixed = await sync(att, [{ type: 'bogus', client_uuid: randomUUID() }, { type: 'day_count', client_uuid: randomUUID(), counted_cash: 1 }]);
check('one bad operation does not block the rest of the batch', mixed.json?.results?.length === 2 && mixed.json.results[0].ok === false);

const day = await call('GET', '/day/summary', { token: owner });
check('owner reads today\'s summary', day.status === 200);
const daySales = await call('GET', '/day/sales', { token: owner });
check('today\'s sales list includes the new sale', (daySales.json?.rows || []).some(r => r.sale_id === saleId));
check('a void needs a reason (400)', (await call('POST', `/sales/${saleId}/void`, { token: owner, body: {} })).status === 400);
check('attendant cannot void (403)', (await call('POST', `/sales/${saleId}/void`, { token: att, body: { reason: 'x' } })).status === 403);
const v = await call('POST', `/sales/${saleId}/void`, { token: owner, body: { reason: 'UAT test', refund_cash: price } });
check('owner voids it with a cash refund', v.status === 200, `got ${v.status} ${v.text.slice(0, 100)}`);
check('voiding twice is refused', (await call('POST', `/sales/${saleId}/void`, { token: owner, body: { reason: 'again' } })).status >= 400);

const dash = await call('GET', '/dashboard', { token: owner });
check('dashboard loads with history', dash.status === 200 && (dash.json?.months || []).length >= 1);
check('dashboard shows debtors from the demo data', (dash.json?.debtors || []).length >= 1);
check('dashboard shows unpaid bills', (dash.json?.unpaid_bills || []).length >= 1);
// Paying a bill: the phone app POSTs with content-type JSON and NO body. That used to be a
// 400 "Bad Request", so no bill could be paid. Overdue or not makes no difference.
// Runs in the sandbox shop so the demo shop's P&L (used for sales demos) never drifts.
const isoDay = offsetDays => new Date(Date.now() + offsetDays * 864e5).toISOString().slice(0, 10);
const tag = Date.now().toString(36);
const JSON_NO_BODY = { 'content-type': 'application/json' };
const overdueBill = await call('POST', '/bills', { token: sbOwner, body: { name: `Smoke overdue ${tag}`, amount: 100, due_date: isoDay(-60) } });
const futureBill = await call('POST', '/bills', { token: sbOwner, body: { name: `Smoke upcoming ${tag}`, amount: 100, due_date: isoDay(30) } });
const overdueId = overdueBill.json?.id, futureId = futureBill.json?.id;
const billsReady = overdueBill.status === 200 && futureBill.status === 200 && !!overdueId && !!futureId;
check('owner adds an overdue bill and an upcoming bill', billsReady, `${overdueBill.status} ${futureBill.status}`);
if (billsReady) {
  const listedBefore = (await call('GET', '/dashboard', { token: sbOwner })).json?.unpaid_bills || [];
  check('both new bills show as unpaid before paying', [overdueId, futureId].every(id => listedBefore.some(b => b.id === id)));
  const attPay = await call('POST', `/bills/${overdueId}/paid`, { token: sbAtt, headers: JSON_NO_BODY });
  check('an attendant cannot mark a bill paid (403)', attPay.status === 403, `got ${attPay.status}`);
  const payOverdue = await call('POST', `/bills/${overdueId}/paid`, { token: sbOwner, headers: JSON_NO_BODY });
  check('owner pays an OVERDUE bill (body-less JSON POST, as the app sends it)', payOverdue.status === 200 && payOverdue.json?.id === overdueId, `got ${payOverdue.status} ${payOverdue.text.slice(0, 100)}`);
  const payFuture = await call('POST', `/bills/${futureId}/paid`, { token: sbOwner, headers: JSON_NO_BODY });
  check('owner pays an upcoming bill early (body-less JSON POST)', payFuture.status === 200 && payFuture.json?.id === futureId, `got ${payFuture.status} ${payFuture.text.slice(0, 100)}`);
  check('paying the same bill twice is refused (409)', (await call('POST', `/bills/${overdueId}/paid`, { token: sbOwner, headers: JSON_NO_BODY })).status === 409);
  const unpaidNow = (await call('GET', '/dashboard', { token: sbOwner })).json?.unpaid_bills || [];
  check('paid bills leave the unpaid list', payOverdue.status === 200 && payFuture.status === 200 && !unpaidNow.some(b => b.id === overdueId || b.id === futureId));
  const badJson = await fetch(API + '/bills', { method: 'POST', headers: { 'content-type': 'application/json', authorization: `Bearer ${sbOwner}` }, body: '{not json' });
  check('malformed JSON is still refused (400)', badJson.status === 400, `got ${badJson.status}`);
} else {
  check('bill payment checks could not run: creating the test bills failed', false, `overdue ${overdueBill.status} ${overdueBill.text.slice(0, 80)}; upcoming ${futureBill.status}`);
}
// Recurring bills (27_recurring_bills.sql): a template stamps out one ordinary bill per period,
// lazily, whenever the owner opens the dashboard. Writes run in the sandbox shop.
const demoDash = await call('GET', '/dashboard', { token: owner });
const demoTemplates = demoDash.json?.recurring_bills || [];
check('demo shop shows its recurring bills (rent, KPLC, levy)', demoTemplates.length >= 3, `${demoTemplates.length}`);
const levy = demoTemplates.find(t => t.name === 'Market levy');
check('opening the dashboard generated this month\'s market levy', !!levy && (demoDash.json?.unpaid_bills || []).some(b => b.template_id === levy.id));
check('demo KPLC bill is shown as an estimate', (demoDash.json?.unpaid_bills || []).some(b => b.name === 'Electricity (KPLC)' && b.amount_estimated === true));

const rbName = `Smoke WiFi ${tag}`;
const rbMade = await call('POST', '/bill-templates', { token: sbOwner, body: { name: rbName, amount: 2000, amount_varies: true, due_day: 10, every_n_months: 1 } });
const rbId = rbMade.json?.id;
check('owner adds a recurring bill', rbMade.status === 200 && !!rbId, `got ${rbMade.status} ${rbMade.text.slice(0, 100)}`);
if (rbId) {
  const sbDash1 = await call('GET', '/dashboard', { token: sbOwner });
  await call('GET', '/dashboard', { token: sbOwner });                     // open it again: must not double up
  const sbDash2 = await call('GET', '/dashboard', { token: sbOwner });
  const rbBills = (sbDash2.json?.unpaid_bills || []).filter(b => b.template_id === rbId);
  check('it is listed under recurring bills', (sbDash1.json?.recurring_bills || []).some(t => t.id === rbId));
  check('this month\'s bill exists, once, after opening the dashboard three times', rbBills.length === 1, `${rbBills.length}`);
  check('a bill whose amount changes is generated as an estimate', rbBills[0]?.amount_estimated === true);
  check('a second live recurring bill with the same name is refused (409)',
    (await call('POST', '/bill-templates', { token: sbOwner, body: { name: rbName, amount: 1, due_day: 5 } })).status === 409);
  check('a recurring bill cannot start in a past month (400)',
    (await call('POST', '/bill-templates', { token: sbOwner, body: { name: `Past ${tag}`, amount: 1, due_day: 5, start_month: isoDay(-40).slice(0, 7) } })).status === 400);
  check('due day 32 is refused (400)',
    (await call('POST', '/bill-templates', { token: sbOwner, body: { name: `D32 ${tag}`, amount: 1, due_day: 32 } })).status === 400);
  check('an attendant cannot add a recurring bill (403)',
    (await call('POST', '/bill-templates', { token: sbAtt, body: { name: `Att ${tag}`, amount: 1, due_day: 5 } })).status === 403);
  check('another shop\'s owner cannot stop it (409, not found)',
    (await call('POST', `/bill-templates/${rbId}/end`, { token: owner })).status === 409);

  const rbBill = rbBills[0]?.id;
  check('paying with a nonsense amount is refused (400)',
    (await call('POST', `/bills/${rbBill}/paid`, { token: sbOwner, body: { amount: 'lots' } })).status === 400);
  const rbPaid = await call('POST', `/bills/${rbBill}/paid`, { token: sbOwner, body: { amount: 2350 } });
  check('owner pays the estimate with the real amount', rbPaid.status === 200 && Number(rbPaid.json?.amount) === 2350, `got ${rbPaid.status} ${rbPaid.text.slice(0, 100)}`);

  const rbEdit = await call('PATCH', `/bill-templates/${rbId}`, { token: sbOwner, body: { name: `${rbName} 2`, amount: 2500, amount_varies: false, due_day: 12 } });
  check('owner edits the recurring bill', rbEdit.status === 200, `got ${rbEdit.status} ${rbEdit.text.slice(0, 100)}`);
  const afterEdit = await call('GET', '/dashboard', { token: sbOwner });
  const editedTpl = (afterEdit.json?.recurring_bills || []).find(t => t.id === rbId);
  check('the edit shows on the template', editedTpl?.name === `${rbName} 2` && Number(editedTpl?.amount) === 2500 && editedTpl?.due_day === 12);
  check('the bill already paid stays paid after the edit',!(afterEdit.json?.unpaid_bills || []).some(b => b.id === rbBill));

  check('owner stops the recurring bill', (await call('POST', `/bill-templates/${rbId}/end`, { token: sbOwner })).status === 200);
  check('stopping it twice is refused (409)', (await call('POST', `/bill-templates/${rbId}/end`, { token: sbOwner })).status === 409);
  // Changed deliberately: stopped templates used to stay listed with "last bill YYYY-MM". They now
  // leave the list at once, and their bills live on only in the reports.
  const stopped = ((await call('GET', '/dashboard', { token: sbOwner })).json?.recurring_bills || []).find(t => t.id === rbId);
  check('a stopped bill leaves the recurring list and cannot be edited',
    !stopped && (await call('PATCH', `/bill-templates/${rbId}`, { token: sbOwner, body: { name: 'x', amount: 1, due_day: 5 } })).status === 409);
  const sbMonth = await call('GET', '/reports?granularity=month', { token: sbOwner });
  check('the stopped bill\'s payment still counts in the month report',
    sbMonth.status === 200 && Number(sbMonth.json?.profit?.bills_accrued) >= 2350, `bills_accrued ${sbMonth.json?.profit?.bills_accrued}`);
  const reuse = await call('POST', '/bill-templates', { token: sbOwner, body: { name: `${rbName} 2`, amount: 2600, due_day: 12 } });
  check('a new recurring bill can reuse a stopped bill\'s name', reuse.status === 200, `got ${reuse.status} ${reuse.text.slice(0, 100)}`);
  if (reuse.json?.id) await call('POST', `/bill-templates/${reuse.json.id}/end`, { token: sbOwner });
} else {
  check('recurring bill checks could not run: creating the template failed', false, `${rbMade.status} ${rbMade.text.slice(0, 80)}`);
}

// The folded Bills tile lists only bills due within 5 days (overdue included). The rule lives in
// the served /sync.js; load that exact file and check it with fixed dates.
const syncSrc = await call('GET', '/sync.js');
const { billsDueSoon } = await import(`data:text/javascript,${encodeURIComponent(syncSrc.text)}`);
const soonIds = billsDueSoon([
  { id: 'over', due_date: '2026-09-28' }, { id: 'today', due_date: '2026-10-01' }, { id: 'in5', due_date: '2026-10-06' },
  { id: 'in6', due_date: '2026-10-07' }, { id: 'paid', due_date: '2026-10-02', paid_at: '2026-09-30T08:00:00Z' },
  { id: 'nextyear', due_date: '2027-01-02' },
], '2026-10-01', 5).map(b => `${b.id}:${b.daysLeft}`).join(',');
check('bills glance: overdue, today and day 5 shown, most urgent first', soonIds === 'over:-3,today:0,in5:5', soonIds);
check('bills glance: day 6, paid and far-off bills left out', !/in6|paid|nextyear/.test(soonIds));
check('bills glance: counts days across a month end', billsDueSoon([{ due_date: '2026-11-02' }], '2026-10-30', 5)[0]?.daysLeft === 3);

check('owner sees the shift report with closed shifts', ((await call('GET', '/shifts', { token: owner })).json?.shifts || []).length >= 10);
for (const g of ['day', 'week', 'month']) {
  const r = await call('GET', `/reports?granularity=${g}`, { token: owner });
  check(`${g} report is free and open`, r.status === 200 && !r.json?.locked);
}
const yr = await call('GET', '/reports?granularity=year', { token: owner });
check('year report is behind the day pass', yr.status === 200 && yr.json?.locked === true);
// Bills by name (28_report_bills_by_name.sql): itemised rows that add up to the bills figure,
// and none at all in a locked report.
check('locked year report carries no bill rows', yr.json && !('bills_by_name' in yr.json));
const lastMonth = await call('GET', `/reports?granularity=month&date=${isoDay(-30)}`, { token: owner });
const lmRows = lastMonth.json?.bills_by_name || [];
check('last month\'s report lists bills by name (rent, KPLC, levy)', lmRows.length >= 3, `${lmRows.length} rows`);
check('the bill rows add up to the report\'s bills figure',
  Math.abs(lmRows.reduce((sum, b) => sum + Number(b.amount), 0) - Number(lastMonth.json?.profit?.bills_accrued)) < 0.005,
  `rows ${lmRows.reduce((sum, b) => sum + Number(b.amount), 0)} vs ${lastMonth.json?.profit?.bills_accrued}`);
check('recurring bills are marked as repeating in the report', lmRows.some(b => b.name === 'Shop Rent' && b.repeats === true));
check('pay instructions say DEMO ONLY, never a real till', /DEMO ONLY/.test(yr.json?.pay?.instructions || ''), yr.json?.pay?.instructions);
check('a second pass request while one is pending is refused (409)',
  (await call('POST', '/reports/purchase', { token: owner, body: { mpesa_code: 'DEMO654321' } })).status === 409);

if (OPERATOR_KEY) {
  const list = await call('GET', '/operator/reports', { headers: { 'x-operator-key': OPERATOR_KEY } });
  const pending = (list.json?.pending || []).find(x => x.code === 'DEMO123456');
  check('operator sees the pending demo pass', list.status === 200 && !!pending, `got ${list.status}`);
  const id = pending?.id;
  if (id) {
    const ok = await call('POST', `/operator/reports/${id}`, { headers: { 'x-operator-key': OPERATOR_KEY }, body: { approve: true } });
    check('operator approves it', ok.status === 200, `got ${ok.status}`);
    const yr2 = await call('GET', '/reports?granularity=year', { token: owner });
    check('year report opens after approval', yr2.status === 200 && !yr2.json?.locked);
  }
} else {
  console.log('SKIP  operator approval (set UAT_OPERATOR_KEY to test it)');
}
check('wrong operator key is refused (401)',
  (await call('GET', '/operator/reports', { headers: { 'x-operator-key': 'not-the-key-123' } })).status === 401);

/* -------------------------------------------------------------- 6. owner housekeeping (sandbox shop) */
section('6. Owner housekeeping in the Sandbox shop');
const pname = `UAT Item ${Date.now()}`;
const np = await call('POST', '/products', { token: sbOwner, body: { name: pname, category: 'Test', sell_price: 700, opening_qty: 5, unit_cost: 300 } });
check('owner adds a product with opening stock', np.status === 200 && np.json?.id, `got ${np.status}`);
check('a duplicate product name is refused (409)',
  (await call('POST', '/products', { token: sbOwner, body: { name: pname, sell_price: 1 } })).status === 409);
const pid = np.json?.id;
check('owner changes its price', (await call('PATCH', `/products/${pid}/price`, { token: sbOwner, body: { sell_price: 750 } })).json?.sell_price == 750);
const del = await sync(sbOwner, [{ type: 'delivery', client_uuid: randomUUID(), product_id: pid, qty: 3, unit_cost: 320 }]);
check('owner receives a delivery', del.json?.results?.[0]?.ok === true);
const wo = await sync(sbOwner, [{ type: 'write_off', client_uuid: randomUUID(), product_id: pid, qty: 1, note: 'UAT damaged' }]);
check('owner writes one off', wo.json?.results?.[0]?.ok === true);
const stockNow = (await call('GET', '/catalogue', { token: sbOwner })).json.products.find(p => p.product_id === pid);
check('stock is 5 + 3 - 1 = 7', Number(stockNow?.on_hand) === 7, stockNow?.on_hand);
check('owner deactivates the product', (await call('PATCH', `/products/${pid}/active`, { token: sbOwner, body: { active: false } })).json?.active === false);

const phone = `2547${String(Date.now() + 7).slice(-8)}`;
const ns = await call('POST', '/staff', { token: sbOwner, body: { name: 'UAT Trainee', phone, pin: '4321' } });
check('owner adds an attendant', ns.status === 200 && ns.json?.id, `got ${ns.status}`);
check('a phone number can only be registered once (409)',
  (await call('POST', '/staff', { token: sbOwner, body: { name: 'Dup', phone, pin: '4321' } })).status === 409);
check('the new attendant can sign in', !!(await login({ phone, pin: '4321' })));
check('owner resets the attendant PIN', (await call('POST', `/staff/${ns.json.id}/reset-pin`, { token: sbOwner, body: { pin: '8765' } })).json?.reset === true);
check('owner renames the attendant', (await call('PATCH', `/staff/${ns.json.id}`, { token: sbOwner, body: { name: 'UAT Trainee 2' } })).json?.name === 'UAT Trainee 2');
check('an attendant with no history can be deleted', (await call('DELETE', `/staff/${ns.json.id}`, { token: sbOwner })).json?.deleted === true);

const billName = `UAT bill ${Date.now()}`;
const b = await call('POST', '/bills', { token: sbOwner, body: { name: billName, amount: 500, due_date: '2030-01-15' } });
check('owner adds a bill', b.status === 200 && b.json?.id);
check('owner marks it paid', (await call('POST', `/bills/${b.json?.id}/paid`, { token: sbOwner })).status === 200);
check('marking it paid twice is refused (409)', (await call('POST', `/bills/${b.json?.id}/paid`, { token: sbOwner })).status === 409);

const st = await call('GET', '/shop/settings', { token: sbOwner });
check('owner reads shop settings', st.status === 200 && st.json?.name === 'Sandbox Practice Shop');
const put = await call('PUT', '/shop/settings', { token: sbOwner, body: { ...st.json, default_float: 1500 } });
check('owner saves shop settings', put.status === 200, `got ${put.status} ${put.text.slice(0, 120)}`);
const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
check('owner uploads a logo', (await call('PUT', '/shop/logo', { token: sbOwner, body: { content_type: 'image/png', data_base64: png } })).status === 200);
check('an SVG logo is refused (400)', (await call('PUT', '/shop/logo', { token: sbOwner, body: { content_type: 'image/svg+xml', data_base64: 'PHN2Zy8+' } })).status === 400);
check('owner removes the logo', (await call('DELETE', '/shop/logo', { token: sbOwner })).status === 200);

/* ---------------------------------------------------------- 6b. deactivation takes effect at once */
const deactPhone = `2547${String(Date.now() + 11).slice(-8)}`;
const deactStaff = await call('POST', '/staff', { token: sbOwner, body: { name: 'UAT Leaver', phone: deactPhone, pin: '3344' } });
check('owner adds a soon-to-be-deactivated attendant', deactStaff.status === 200 && deactStaff.json?.id, `got ${deactStaff.status}`);
const deactProduct = await call('POST', '/products', { token: sbOwner, body: { name: `UAT Leaver Item ${Date.now()}`, sell_price: 200, opening_qty: 5, unit_cost: 50 } });
const deactPid = deactProduct.json?.id;
const deactToken = await signIn('the soon-to-be-deactivated attendant signs in', { phone: deactPhone, pin: '3344' });
const beforeCat = await call('GET', '/catalogue', { token: deactToken });
check('while active, the attendant sees the catalogue', beforeCat.status === 200 && beforeCat.json?.products?.length > 0);
const deactOpen = await call('POST', '/shifts/open', { token: deactToken, body: { opening_float: 0 } });
check('while active, the attendant opens a shift', deactOpen.status === 200, `got ${deactOpen.status}`);
check('owner deactivates the attendant (GT-UAT-003)',
  (await call('PATCH', `/staff/${deactStaff.json.id}/active`, { token: sbOwner, body: { active: false } })).json?.active === false);
// Same token as before this point on -- the whole defect was that it kept working for up to 30 days.
const afterCat = await call('GET', '/catalogue', { token: deactToken });
check("deactivated attendant's stale token sees an empty catalogue, not the shop's stock",
  afterCat.status === 200 && afterCat.json?.products?.length === 0, `got ${afterCat.json?.products?.length} products`);
const afterShift = await call('GET', '/shifts/current', { token: deactToken });
check("deactivated attendant's own open shift is no longer visible", afterShift.json?.open === false, JSON.stringify(afterShift.json));
const deactWO = await sync(deactToken, [{ type: 'write_off', client_uuid: randomUUID(), product_id: deactPid, qty: 1 }]);
check('deactivated attendant cannot write off stock, and it is not retried',
  deactWO.json?.results?.[0]?.ok === false && deactWO.json.results[0].retryable === false, JSON.stringify(deactWO.json?.results?.[0]));
const deactSale = await sync(deactToken, [{ type: 'sale', client_uuid: randomUUID(), lines: [{ product_id: deactPid, qty: 1, unit_price: 200 }], payments: [] }]);
check('deactivated attendant cannot record a sale', deactSale.json?.results?.[0]?.ok === false, JSON.stringify(deactSale.json?.results?.[0]));
const deactClose = await call('POST', '/shifts/close', { token: deactToken, body: { counted_cash: 0 } });
check('deactivated attendant cannot close their own shift (409)', deactClose.status === 409, `got ${deactClose.status}`);

// A fresh sign-in (not a stale token) with the right PIN must say why, not a generic auth error.
const deactRelogin = await call('POST', '/auth/login', { body: { phone: deactPhone, pin: '3344' } });
check('a deactivated account signing in with the right PIN is told why',
  deactRelogin.status === 403 && deactRelogin.json?.error === 'You are no longer an attendant at this shop',
  `got ${deactRelogin.status} ${deactRelogin.text.slice(0, 120)}`);
// A WRONG PIN for that same account must still say the generic thing -- telling a
// guesser "this account exists but is deactivated" would be a new information leak.
const deactWrongPin = await call('POST', '/auth/login', { body: { phone: deactPhone, pin: '0000' } });
check('a wrong PIN for a deactivated account reveals nothing extra',
  deactWrongPin.status === 401 && deactWrongPin.json?.error === 'Wrong phone or PIN',
  `got ${deactWrongPin.status} ${deactWrongPin.text.slice(0, 120)}`);

/* ---------------------------------------------------------- 6c. attendant write-offs need owner approval */
const woProduct = await call('POST', '/products', { token: sbOwner, body: { name: `UAT Writeoff Item ${Date.now()}`, sell_price: 300, opening_qty: 10, unit_cost: 100 } });
const woPid = woProduct.json?.id;
const onHandBefore = (await call('GET', '/catalogue', { token: sbOwner })).json.products.find(p => p.product_id === woPid)?.on_hand;
const woReq = await sync(sbAtt, [{ type: 'write_off', client_uuid: randomUUID(), product_id: woPid, qty: 2, note: 'Water damage' }]);
const woResult = woReq.json?.results?.[0];
check('attendant write-off is accepted as pending, not applied', woResult?.ok === true && woResult?.pending === true && !!woResult?.request_id, JSON.stringify(woResult));
const onHandPending = (await call('GET', '/catalogue', { token: sbOwner })).json.products.find(p => p.product_id === woPid)?.on_hand;
check('stock is unchanged while the request is pending', onHandPending === onHandBefore, `${onHandBefore} -> ${onHandPending}`);
check('attendant cannot see the pending list (403)', (await call('GET', '/writeoffs/pending', { token: sbAtt })).status === 403);
const pending = (await call('GET', '/writeoffs/pending', { token: sbOwner })).json?.requests || [];
const pendingRow = pending.find(r => r.id === woResult.request_id);
check('owner sees the pending write-off with its details', pendingRow?.qty === 2 && pendingRow?.note === 'Water damage', JSON.stringify(pendingRow));
check('attendant cannot decide a write-off (403)', (await call('POST', `/writeoffs/${woResult.request_id}/decide`, { token: sbAtt, body: { approve: true } })).status === 403);
check('rejecting without a reason is refused (400)', (await call('POST', `/writeoffs/${woResult.request_id}/decide`, { token: sbOwner, body: { approve: false } })).status === 400);
check('owner approves the write-off', (await call('POST', `/writeoffs/${woResult.request_id}/decide`, { token: sbOwner, body: { approve: true } })).status === 200);
const onHandApproved = (await call('GET', '/catalogue', { token: sbOwner })).json.products.find(p => p.product_id === woPid)?.on_hand;
check('stock drops by exactly the approved quantity', Number(onHandApproved) === Number(onHandBefore) - 2, `${onHandBefore} -> ${onHandApproved}`);
check('deciding the same request twice is a conflict (409)', (await call('POST', `/writeoffs/${woResult.request_id}/decide`, { token: sbOwner, body: { approve: true } })).status === 409);
const woReplay = await sync(sbAtt, [{ type: 'write_off', client_uuid: woResult.client_uuid, product_id: woPid, qty: 2, note: 'Water damage' }]);
check('replaying the same write-off client_uuid does not create a second request', woReplay.json?.results?.[0]?.request_id === woResult.request_id);

const woReject = await sync(sbAtt, [{ type: 'write_off', client_uuid: randomUUID(), product_id: woPid, qty: 1 }]);
const rejectId = woReject.json?.results?.[0]?.request_id;
check('owner refuses a write-off with a reason', (await call('POST', `/writeoffs/${rejectId}/decide`, { token: sbOwner, body: { approve: false, note: 'Looked fine to me' } })).status === 200);
const onHandRejected = (await call('GET', '/catalogue', { token: sbOwner })).json.products.find(p => p.product_id === woPid)?.on_hand;
check('a refused write-off never touches stock', onHandRejected === onHandApproved, `${onHandApproved} -> ${onHandRejected}`);
const pendingAfter = (await call('GET', '/writeoffs/pending', { token: sbOwner })).json?.requests || [];
check('decided requests leave the pending list', !pendingAfter.some(r => r.id === rejectId || r.id === woResult.request_id));
// The owner's own write-off is untouched by this feature -- still immediate, no approval loop.
const ownerWO = await sync(sbOwner, [{ type: 'write_off', client_uuid: randomUUID(), product_id: woPid, qty: 1, note: 'Owner spot-check' }]);
check('owner write-offs stay immediate, no approval needed', ownerWO.json?.results?.[0]?.ok === true && !ownerWO.json.results[0].pending, JSON.stringify(ownerWO.json?.results?.[0]));

/* -------------------------------------------------------------- 7. validation */
section('7. Bad input gets a plain answer, not a crash');
for (const [label, method, path, body, want, token] of [
  ['bad report date', 'GET', '/day/summary?date=2026-02-30', undefined, 400, owner],
  ['bad report type', 'GET', '/reports?granularity=decade', undefined, 400, owner],
  ['negative price', 'PATCH', `/products/${demoProduct.product_id}/price`, { sell_price: -5 }, 400, owner],
  ['PIN with letters', 'POST', '/auth/change-pin', { current_pin: '1234', new_pin: 'abcd' }, 400, owner],
  ['wrong current PIN', 'POST', '/auth/change-pin', { current_pin: '0000', new_pin: '4444' }, 409, owner],
  ['bad phone for new staff', 'POST', '/staff', { name: 'X', phone: 'abc', pin: '1234' }, 400, sbOwner],
  ['not a real ID', 'PATCH', '/products/not-a-uuid/price', { sell_price: 5 }, 400, owner],
  ['M-Pesa code of the wrong length', 'POST', '/reports/purchase', { mpesa_code: 'ABC' }, 400, owner],
  ['closing with no count', 'POST', '/shifts/close', {}, 400, att],
  ['bad shop hours', 'PUT', '/shop/settings', { default_float: 0, open_time: '20:00', close_time: '09:00', trading_days: [1] }, 400, sbOwner],
]) {
  const r = await call(method, path, { token, body });
  check(`${label} -> ${want}`, r.status === want, `got ${r.status} ${r.text.slice(0, 100)}`);
}
const big = Array.from({ length: 201 }, () => ({ type: 'day_count', client_uuid: randomUUID(), counted_cash: 1 }));
check('a sync batch over 200 is refused (413)', (await sync(att, big)).status === 413);

/* -------------------------------------------------------------- 8. basic performance */
section('8. Basic performance');
async function timeIt(n, fn) {
  const t = [];
  for (let i = 0; i < n; i++) { const s = performance.now(); await fn(); t.push(performance.now() - s); }
  t.sort((a, b) => a - b);
  return { p50: t[Math.floor(n * 0.5)], p95: t[Math.floor(n * 0.95) - 1] || t[n - 1] };
}
const LIMIT = Number(process.env.UAT_P95_LIMIT_MS || 1500);   // generous: Render free tier + Neon cold starts
const cat = await timeIt(30, () => call('GET', '/catalogue', { token: att }));
console.log(`      catalogue p50 ${cat.p50.toFixed(0)} ms, p95 ${cat.p95.toFixed(0)} ms`);
check(`catalogue p95 under ${LIMIT} ms`, cat.p95 < LIMIT);
const d = await timeIt(10, () => call('GET', '/dashboard', { token: owner }));
console.log(`      dashboard p50 ${d.p50.toFixed(0)} ms, p95 ${d.p95.toFixed(0)} ms`);
check(`dashboard p95 under ${LIMIT} ms`, d.p95 < LIMIT);
{
  const s = performance.now();
  const rs = await Promise.all(Array.from({ length: 20 }, () => call('GET', '/catalogue', { token: att })));
  const ms = performance.now() - s;
  console.log(`      20 parallel catalogue reads in ${ms.toFixed(0)} ms`);
  check('20 parallel reads all succeed', rs.every(r => r.status === 200));
}
{
  const ops = Array.from({ length: 200 }, () => ({ type: 'day_count', client_uuid: randomUUID(), counted_cash: 1 }));
  const s = performance.now();
  const r = await sync(att, ops);
  const ms = performance.now() - s;
  console.log(`      200-operation offline batch replayed in ${ms.toFixed(0)} ms`);
  check('a full 200-operation batch is answered for every row', r.json?.results?.length === 200);
}

/* -------------------------------------------------------------- summary */
console.log(`\n===================================================\n  ${pass} passed, ${fail} failed\n===================================================`);
if (fail) { console.log('Failed:\n  - ' + failures.join('\n  - ')); process.exit(1); }

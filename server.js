/* ============================================================================
 * GentsThriftKe — API
 *
 * The one idea worth understanding here:  this service holds NO permissions of
 * its own.  It connects as gt_app, which owns nothing, and then on every single
 * request opens a transaction and does
 *
 *     SET LOCAL app.staff_id = <the caller>;
 *     SET LOCAL ROLE gt_owner | gt_attendant;
 *
 * SET LOCAL is transaction-scoped, so a pooled connection can never carry one
 * person's privileges into the next person's request.  Everything the attendant
 * is not allowed to do is refused by Postgres, not by an `if` in this file.
 * A bug in the routing below is a bug; it is not a way to read the cost prices.
 * ========================================================================== */

'use strict';
const Fastify = require('fastify');
const { Pool, types } = require('pg');
const jwt = require('jsonwebtoken');
const { readFile } = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const { readEnvironment, assertSafeToStart, markPage } = require('./lib/environment');

// Production leaves APP_ENV unset and gets exactly the behaviour it always had.
// APP_ENV=uat turns on the demo markings and the start-up safety checks.
let ENV;
try { ENV = readEnvironment(); } catch (e) { console.error(e.message); process.exit(1); }

// node-postgres's default DATE parser builds a JS Date from local wall-clock
// components, then Fastify serialises it to JSON via .toISOString() (UTC) -
// on a server whose OS timezone is ahead of UTC (this one runs in
// Africa/Nairobi, UTC+3), that silently shifts every plain `date` column back
// by one calendar day. Returning the raw 'YYYY-MM-DD' string instead avoids
// the round-trip entirely, for every date column, not just the ones we've hit
// this bug on before.
types.setTypeParser(types.builtins.DATE, val => val);

const PORT       = process.env.PORT || 3000;
const JWT_SECRET = process.env.JWT_SECRET;
const DB_URL     = process.env.DATABASE_URL;
const SSL_KEY    = process.env.SSL_KEY_PATH;
const SSL_CERT   = process.env.SSL_CERT_PATH;
const SSL_PFX    = process.env.SSL_PFX_PATH;
const SSL_PFX_PW = process.env.SSL_PFX_PASS;

if (!JWT_SECRET || JWT_SECRET.length < 32) {
  console.error('JWT_SECRET must be set to at least 32 characters.');
  process.exit(1);
}
if (!DB_URL) { console.error('DATABASE_URL must be set.'); process.exit(1); }

const pool = new Pool({
  connectionString: DB_URL,
  max: 10,
  idleTimeoutMillis: 30_000,
  ssl: process.env.PGSSL === 'require' ? { rejectUnauthorized: false } : undefined,
});

/* TRUST_PROXY: unset keeps the historical `true` (trust every X-Forwarded-For hop).
 * A number trusts that many proxy hops (Render sits one hop in front), which stops a
 * client from forging its own address to dodge the operator-key lockout. Try it on UAT
 * first; see UAT.md, defect GT-UAT-001. */
function trustProxySetting(raw) {
  if (raw == null || raw === '') return true;
  if (/^\d+$/.test(raw)) return Number(raw);
  if (raw === 'false') return false;
  return true;
}

const app = Fastify({
  logger: {
    level: process.env.LOG_LEVEL || 'info',
    // UAT log lines carry env=uat so they can never be mistaken for the live shop's.
    ...(ENV.isUat ? { base: { env: ENV.name, pid: process.pid, hostname: os.hostname() } } : {}),
  },
  trustProxy: trustProxySetting(process.env.TRUST_PROXY),
});

/* A POST with no body (e.g. "Mark paid") that still says content-type: application/json
 * is refused by Fastify's stock parser with 400 "Bad Request", which stopped owners paying
 * bills. Treat an empty body as "no body" and leave every other case to Fastify's own JSON
 * parser, so malformed JSON is still a 400 and prototype-poisoning protection is kept.
 * Every route reads req.body defensively (req.body?.x or req.body || {}), so an undefined
 * body is safe. A new handler MUST do the same: a bare req.body.x would now be a 500 on an
 * empty body instead of a 400. */
const stockJsonParser = app.getDefaultJsonParser('error', 'error');
app.addContentTypeParser('application/json', { parseAs: 'string' }, (req, body, done) =>
  body === '' ? done(null, undefined) : stockJsonParser(req, body, done));

/* An idle pooled connection that the database closes (Neon restarts, maintenance, a
 * UAT rebuild) emits 'error' on the pool. With no listener, Node treats that as an
 * uncaught exception and the whole API process dies. The pool has already discarded
 * the broken client and will open a fresh one on the next request, so log and carry on.
 * (Defect GT-UAT-002; the only change in this branch that affects production behaviour.) */
pool.on('error', err => app.log.error({ err }, 'idle database connection was closed by the server; the pool will reconnect'));

if (ENV.isUat) {
  // Every UAT response says what it is, and search engines are told to stay away.
  app.addHook('onSend', async (req, reply, payload) => {
    reply.header('X-Environment', ENV.name);
    reply.header('X-Robots-Tag', 'noindex, nofollow');
    return payload;
  });
  app.get('/robots.txt', async (req, reply) => reply.type('text/plain').send('User-agent: *\nDisallow: /\n'));
}

/* -------------------------------------------------------------- phone app */
// Keep the phone UI on the same origin as the API. That avoids CORS entirely
// and means the browser's auth token never has to cross an extra origin.
app.get('/', async (req, reply) => {
  try {
    const html = await readFile(path.join(__dirname, 'gentsthrift.html'), 'utf8');
    return reply.type('text/html; charset=utf-8').send(markPage(html, ENV, { withDemoLogins: true }));
  } catch (e) {
    req.log.error(e, 'phone app is missing');
    return reply.code(404).send({ error: 'Phone app is not installed' });
  }
});

app.get('/sync.js', async (req, reply) => {
  try {
    const script = await readFile(path.join(__dirname, 'public', 'sync.js'), 'utf8');
    return reply.type('application/javascript; charset=utf-8').send(script);
  } catch (e) {
    req.log.error(e, 'sync client is missing');
    return reply.code(404).send({ error: 'Sync client is not installed' });
  }
});

/* -------------------------------------------------------------- helpers */

/** Run a function inside a transaction bound to one person's identity+role. */
async function asStaff(staff, fn) {
  const c = await pool.connect();
  try {
    await c.query('BEGIN');
    await c.query('SELECT set_config($1,$2,true)', ['app.staff_id', staff.id]);
    // A real request through this server, as opposed to a trusted admin script
    // (uat/sql/demo_seed.sql, backfill-sales-entry.mjs) calling the same SQL
    // functions directly. Set here rather than checked via session_user/role,
    // because a custom GUC is the one thing that survives a SECURITY DEFINER
    // function's owner-switch intact -- current_user/current_role inside one
    // always report the function's owner, never what SET ROLE established in
    // the caller, and the connecting Postgres login role isn't a reliable
    // signal either (CI's own test job runs this server as the postgres
    // superuser, not gt_app, on purpose -- see GT-SEC-002).
    await c.query("SELECT set_config('app.live_call','true',true)");
    await c.query(`SET LOCAL ROLE ${staff.role === 'owner' ? 'gt_owner' : 'gt_attendant'}`);
    const out = await fn(c);
    await c.query('COMMIT');
    return out;
  } catch (e) {
    await c.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    c.release();
  }
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const PHONE_RE = /^\+?[0-9]{9,15}$/;
const PIN_RE = /^[0-9]{4,6}$/;

/* Postgres tells us plainly when a rule was broken; pass that through rather
 * than inventing a generic 500 that hides what actually happened. */
function toHttp(err) {
  switch (err.code) {
    case 'P0001': return { status: 409, message: err.message };           // raise exception
    case '23505': return { status: 409, message: 'Already recorded' };     // unique
    case '23503': return { status: 400, message: 'Unknown reference' };    // fk
    case '23514': return { status: 400, message: err.message };            // check
    case '42501': return { status: 403, message: 'Not allowed for your role' };
    case '22P02': return { status: 400, message: 'That ID is not valid' };  // bad uuid literal
    default:      return { status: 500, message: 'Something went wrong' };
  }
}

/* Every route below does the same thing on failure: convert a Postgres error
 * (or a hand-thrown one with a matching .code) into an HTTP status/message via
 * toHttp(), log it, and reply. `overrides` lets a route give a friendlier,
 * resource-specific message for one error code (e.g. a duplicate phone
 * number) without repeating the try/catch boilerplate to do it. */
function withErrors(fn, overrides = {}) {
  return async (req, reply) => {
    try {
      return await fn(req, reply);
    } catch (e) {
      if (overrides[e.code]) return reply.code(409).send({ error: overrides[e.code] });
      const h = toHttp(e);
      req.log.error(e);
      return reply.code(h.status).send({ error: h.message });
    }
  };
}

/* -------------------------------------------------------------- auth */

app.decorate('auth', async (req, reply) => {
  const h = req.headers.authorization || '';
  if (!h.startsWith('Bearer ')) return reply.code(401).send({ error: 'Sign in first' });
  try {
    req.staff = jwt.verify(h.slice(7), JWT_SECRET);
  } catch {
    return reply.code(401).send({ error: 'Your session expired, sign in again' });
  }
});

app.decorate('ownerOnly', async (req, reply) => {
  if (req.staff?.role !== 'owner') {
    return reply.code(403).send({ error: 'Only the owner can do that' });
  }
});

// A shop phone gets left on a counter. Short PIN, hard rate limit.
const attempts = new Map();
function throttle(phone) {
  const now = Date.now();
  const a = attempts.get(phone) || { n: 0, until: 0, last: now };
  if (a.until > now) return Math.ceil((a.until - now) / 1000);
  return 0;
}
function noteFailure(phone) {
  const a = attempts.get(phone) || { n: 0, until: 0, last: 0 };
  a.n += 1;
  a.last = Date.now();
  if (a.n >= 5) { a.until = Date.now() + 15 * 60_000; a.n = 0; }
  attempts.set(phone, a);
}
// A phone with no failed attempts for 30 minutes has nothing worth
// remembering — the lockout window itself is only 15 minutes — so without
// this, a phone number that's mistyped a few times and never retried (or a
// bot trying random numbers) would sit in this Map forever.
setInterval(() => {
  const cutoff = Date.now() - 30 * 60_000;
  for (const [phone, a] of attempts) if (a.last < cutoff) attempts.delete(phone);
}, 30 * 60_000).unref();

app.post('/auth/login', withErrors(async (req, reply) => {
  const { phone, pin } = req.body || {};
  if (!phone || !pin) return reply.code(400).send({ error: 'Phone and PIN are both needed' });

  const wait = throttle(phone);
  if (wait) return reply.code(429).send({ error: `Too many tries. Wait ${Math.ceil(wait/60)} minutes.` });

  // The PIN is checked by pgcrypto; the plaintext never lives in this process
  // beyond the parameter binding. staff now has row-level security scoped to
  // a shop the caller isn't authenticated into yet, so login goes through a
  // SECURITY DEFINER function that can see every shop, same as sp_record_sale
  // does for cost. Every other route's DB call goes through withErrors so a
  // transient failure here logs a real stack trace instead of an unhandled
  // rejection Fastify would otherwise turn into a bare, unlogged 500.
  const { rows } = await pool.query(
    `SELECT id, name, phone, role, shop_id FROM fn_authenticate_staff($1, $2)`,
    [String(phone), String(pin)]);

  if (!rows.length) {
    noteFailure(phone);
    // Only true when phone AND pin are both correct for a deactivated row, so this
    // never tells someone who doesn't know the PIN that the account even exists.
    const { rows: deact } = await pool.query(`SELECT fn_login_deactivated($1, $2) AS d`, [String(phone), String(pin)]);
    if (deact[0]?.d) return reply.code(403).send({ error: 'You are no longer an attendant at this shop' });
    return reply.code(401).send({ error: 'Wrong phone or PIN' });
  }
  attempts.delete(phone);

  const staff = rows[0];
  const token = jwt.sign({ id: staff.id, name: staff.name, role: staff.role, shop_id: staff.shop_id },
                         JWT_SECRET, { expiresIn: '30d' });   // shop phones stay signed in
  return { token, staff: { id: staff.id, name: staff.name, phone: staff.phone, role: staff.role } };
}));

// Self-service: update my own name/phone. Requires the current PIN, same as
// changing it, since the phone number is also the login identifier.
app.post('/auth/update-profile', { preHandler: [app.auth] }, withErrors(async (req, reply) => {
  const current = String(req.body?.current_pin || '');
  const name = req.body?.name != null ? String(req.body.name).trim() : null;
  const phone = req.body?.phone != null ? String(req.body.phone).trim() : null;
  if (name === '') return reply.code(400).send({ error: 'Name cannot be blank' });
  if (phone !== null && !PHONE_RE.test(phone)) return reply.code(400).send({ error: 'Enter a valid phone number' });
  if (name === null && phone === null) return reply.code(400).send({ error: 'Nothing to update' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE staff SET name = COALESCE($2, name), phone = COALESCE($3, phone)
        WHERE id = $1 AND pin_hash = crypt($4, pin_hash)
        RETURNING id, name, phone, role`,
      [req.staff.id, name, phone, current]);
    if (!rows.length) throw Object.assign(new Error('Current PIN is incorrect'), { code: 'P0001' });
    return rows[0];
  });
}, { '23505': 'That phone number is already registered' }));

// Self-service: change my own PIN. Works for owner and attendant alike.
app.post('/auth/change-pin', { preHandler: [app.auth] }, withErrors(async (req, reply) => {
  const current = String(req.body?.current_pin || '');
  const next = String(req.body?.new_pin || '');
  if (!PIN_RE.test(next)) return reply.code(400).send({ error: 'New PIN must be 4 to 6 digits' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE staff SET pin_hash = crypt($2, gen_salt('bf'))
        WHERE id = $1 AND pin_hash = crypt($3, pin_hash) RETURNING id`,
      [req.staff.id, next, current]);
    if (!rows.length) throw Object.assign(new Error('Current PIN is incorrect'), { code: 'P0001' });
    return { changed: true };
  });
}));

/* -------------------------------------------------------------- catalogue */

// Everyone gets this. The attendant's version simply has no cost column,
// because the view they are allowed to read does not contain one.
app.get('/catalogue', { preHandler: [app.auth] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => {
    const q = req.staff.role === 'owner'
      ? `SELECT product_id, name, category, sell_price, on_hand, stock_status,
                avg_cost, stock_value_cost
           FROM v_stock_on_hand WHERE active ORDER BY name`
      : `SELECT product_id, name, category, sell_price, on_hand, stock_status
           FROM v_catalogue_public ORDER BY name`;
    return { products: (await c.query(q)).rows };
  });
}));

app.post('/products', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const name = (req.body?.name || '').trim();
  const price = Number(req.body?.sell_price);
  const reorder = req.body?.reorder_level != null ? Number(req.body.reorder_level) : null;
  if (!name) return reply.code(400).send({ error: 'Name is required' });
  if (!Number.isFinite(price) || price < 0) return reply.code(400).send({ error: 'Enter a valid sell price' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `INSERT INTO product (name, category, sell_price, reorder_level)
       VALUES ($1,$2,$3,COALESCE($4,2)) RETURNING id, name, category, sell_price, reorder_level`,
      [name, (req.body?.category || 'Other').trim(), price, Number.isFinite(reorder) ? reorder : null]);
    const product = rows[0];

    const qty = Number(req.body?.opening_qty);
    if (Number.isFinite(qty) && qty > 0) {
      const cost = Number(req.body?.unit_cost);
      if (!Number.isFinite(cost) || cost < 0) {
        throw Object.assign(new Error('Enter a valid unit cost for opening stock'), { code: '23514' });
      }
      await c.query(
        `SELECT sp_receive_stock(gen_random_uuid(), $1, $2, $3, $4, now(), 'Opening stock')`,
        [product.id, qty, cost, req.staff.id]);
    }
    return product;
  });
}, { '23505': 'A product with that name already exists' }));

/* -------------------------------------------------------------- team
 *
 * An owner manages their own attendants. Which shop "own" means is never
 * passed by this code — shop_id is filled in and checked by the database
 * (trg_set_shop_id and the staff RLS policies), so there is no query here
 * whose mistake could leak or edit another shop's team.
 */

app.get('/staff', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => ({
    staff: (await c.query(
      `SELECT id, name, phone, active, created_at FROM staff
        WHERE role = 'attendant' ORDER BY name`)).rows,
  }));
}));

app.post('/staff', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const name = (req.body?.name || '').trim();
  const phone = (req.body?.phone || '').trim();
  const pin = String(req.body?.pin || '');
  if (!name) return reply.code(400).send({ error: 'Name is required' });
  if (!PHONE_RE.test(phone)) return reply.code(400).send({ error: 'Enter a valid phone number' });
  if (!PIN_RE.test(pin)) return reply.code(400).send({ error: 'PIN must be 4 to 6 digits' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `INSERT INTO staff (name, phone, role, pin_hash)
       VALUES ($1,$2,'attendant',crypt($3, gen_salt('bf')))
       RETURNING id, name, phone, active, created_at`,
      [name, phone, pin]);
    return rows[0];
  });
}, { '23505': 'That phone number is already registered' }));

app.post('/staff/:id/reset-pin', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const pin = String(req.body?.pin || '');
  if (!PIN_RE.test(pin)) return reply.code(400).send({ error: 'PIN must be 4 to 6 digits' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE staff SET pin_hash = crypt($2, gen_salt('bf'))
        WHERE id = $1 AND role = 'attendant' RETURNING id, name`,
      [req.params.id, pin]);
    if (!rows.length) return reply.code(404).send({ error: 'No such attendant' });
    return { reset: true, staff: rows[0] };
  });
}));

app.patch('/staff/:id/active', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const active = !!req.body?.active;
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE staff SET active = $2 WHERE id = $1 AND role = 'attendant'
       RETURNING id, name, active`,
      [req.params.id, active]);
    if (!rows.length) return reply.code(404).send({ error: 'No such attendant' });
    return rows[0];
  });
}));

app.patch('/staff/:id', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const name = req.body?.name != null ? String(req.body.name).trim() : null;
  const phone = req.body?.phone != null ? String(req.body.phone).trim() : null;
  if (name === '' ) return reply.code(400).send({ error: 'Name cannot be blank' });
  if (phone !== null && !PHONE_RE.test(phone)) return reply.code(400).send({ error: 'Enter a valid phone number' });
  if (name === null && phone === null) return reply.code(400).send({ error: 'Nothing to update' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE staff SET name = COALESCE($2, name), phone = COALESCE($3, phone)
        WHERE id = $1 AND role = 'attendant'
        RETURNING id, name, phone, active`,
      [req.params.id, name, phone]);
    if (!rows.length) return reply.code(404).send({ error: 'No such attendant' });
    return rows[0];
  });
}, { '23505': 'That phone number is already registered' }));

app.delete('/staff/:id', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `DELETE FROM staff WHERE id = $1 AND role = 'attendant' RETURNING id`,
      [req.params.id]);
    if (!rows.length) return reply.code(404).send({ error: 'No such attendant' });
    return { deleted: true };
  });
  // Sales, shifts or stock movements already reference this attendant — the
  // foreign keys refuse to let their history be orphaned. Deactivate instead.
}, { '23503': 'This attendant has recorded activity and cannot be deleted. Deactivate them instead.' }));

/* -------------------------------------------------------------- sync
 *
 * The phone works offline and keeps a queue.  It posts the whole queue whenever
 * it has signal.  Each operation carries a client_uuid minted on the device, so
 * posting the same batch five times over a bad connection produces one sale.
 *
 * Each operation runs in its own transaction: one bad row (a piece that sold
 * out while the phone was offline) must not throw away the other nine.
 */
app.post('/sync', { preHandler: [app.auth] }, async (req, reply) => {
  const ops = Array.isArray(req.body?.operations) ? req.body.operations : [];
  if (ops.length > 200) return reply.code(413).send({ error: 'Send at most 200 at a time' });

  const results = [];
  for (const op of ops) {
    try {
      if (!UUID.test(op.client_uuid || '')) throw Object.assign(new Error('Bad client_uuid'), { code: '23514' });

      const out = await asStaff(req.staff, async c => {
        switch (op.type) {
          case 'sale': {
            const { rows } = await c.query(
              `SELECT sp_record_sale($1,$2,$3::jsonb,$4::jsonb,$5,$6,
                                     COALESCE($7::timestamptz, now()),$8,$9::numeric,$10) AS id`,
              [op.client_uuid, req.staff.id, JSON.stringify(op.lines || []),
               JSON.stringify(op.payments || []), op.customer_name || null,
               op.customer_phone || null, op.occurred_at || null, op.note || null,
               // a queued sale from before discounts existed has no discount field: that means none
               Number.isFinite(Number(op.discount)) ? Number(op.discount) : 0,
               typeof op.discount_reason === 'string' ? op.discount_reason.slice(0, 200) : null]);
            return { sale_id: rows[0].id };
          }
          case 'payment': {           // clearing a debt later
            const replay = await c.query(`SELECT 1 FROM payment WHERE client_uuid=$1`, [op.client_uuid]);
            if (!replay.rowCount) {
              const sale = await c.query(`SELECT status FROM sale WHERE id=$1`, [op.sale_id]);
              if (sale.rows[0]?.status === 'void') {
                throw Object.assign(new Error('That sale was voided, so it cannot take a payment'), { code: 'P0001' });
              }
            }
            const { rows } = await c.query(
              `INSERT INTO payment (sale_id, client_uuid, method, amount, staff_id, shift_id, mpesa_ref)
               VALUES ($1,$2,$3,$4,$5,
                       (SELECT id FROM shift WHERE staff_id=$5 AND closed_at IS NULL),$6)
               ON CONFLICT (client_uuid) DO UPDATE SET amount = payment.amount
               RETURNING id`,
              [op.sale_id, op.client_uuid, op.method, op.amount, req.staff.id, op.mpesa_ref || null]);
            return { payment_id: rows[0].id };
          }
          case 'waive_discount': {    // clearing an already-recorded debt as a discount; owner only
            await c.query(`SELECT sp_waive_debt($1,$2,$3,$4,$5)`,
              [op.client_uuid, op.sale_id, req.staff.id, op.amount, op.reason || null]);
            return { sale_id: op.sale_id };
          }
          case 'delivery': {          // owner only; RLS refuses the attendant
            const { rows } = await c.query(
              `SELECT sp_receive_stock($1,$2,$3,$4,$5,COALESCE($6::timestamptz,now()),$7) AS id`,
              [op.client_uuid, op.product_id, op.qty, op.unit_cost, req.staff.id,
               op.occurred_at || null, op.note || null]);
            return { movement_id: rows[0].id };
          }
          case 'write_off': {
            // Owner: immediate, same as before. Attendant: queued for owner approval
            // (GT-UAT-004) -- stock does not move until it's decided; enforced by
            // the database (the attendant role can no longer INSERT reason='write_off'
            // directly), not by this branch.
            if (req.staff.role === 'owner') {
              const { rows } = await c.query(
                `INSERT INTO stock_movement (client_uuid, product_id, qty_delta, reason, staff_id, note)
                 VALUES ($1,$2,$3,'write_off',$4,$5)
                 ON CONFLICT (client_uuid) DO NOTHING RETURNING id`,
                [op.client_uuid, op.product_id, -Math.abs(op.qty), req.staff.id, op.note || null]);
              return { movement_id: rows[0]?.id ?? null };
            }
            const { rows } = await c.query(
              `SELECT sp_request_writeoff($1,$2,$3,$4,$5) AS id`,
              [op.client_uuid, req.staff.id, op.product_id, Math.abs(op.qty), op.note || null]);
            return { request_id: rows[0].id, pending: true };
          }
          case 'cash_out': {          // cash leaving the till: bank drop, supplier, bill, other
            const { rows } = await c.query(
              `SELECT sp_record_cash_out($1,$2,$3,$4,COALESCE($5::timestamptz, now())) AS id`,
              [op.client_uuid, op.amount, op.reason, op.note || null, op.occurred_at || null]);
            return { cash_out_id: rows[0].id };
          }
          case 'day_count': {         // the evening count of the till, by whoever closes the day
            await c.query(`SELECT sp_record_day_count($1,$2,COALESCE($3::timestamptz, now()))`,
              [op.client_uuid, op.counted_cash, op.occurred_at || null]);
            return { recorded: true };   // nothing else is ever returned: no expected cash, no variance
          }
          default:
            throw Object.assign(new Error(`Unknown operation "${op.type}"`), { code: '23514' });
        }
      });
      results.push({ client_uuid: op.client_uuid, ok: true, ...out });
    } catch (e) {
      const h = toHttp(e);
      req.log.warn({ err: e, op: op.type }, 'sync operation rejected');
      // ok:false with a reason the phone can show the attendant in plain words,
      // and a retryable flag so the queue knows whether to keep the row.
      results.push({
        client_uuid: op.client_uuid, ok: false, error: h.message,
        retryable: h.status >= 500,
      });
    }
  }
  return { results, server_time: new Date().toISOString() };
});

/* -------------------------------------------------------------- shifts */

app.post('/shifts/open', { preHandler: [app.auth] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `INSERT INTO shift (staff_id, opening_float) VALUES ($1,$2) RETURNING id, opened_at`,
      [req.staff.id, req.body?.opening_float ?? 0]);
    return rows[0];
  });
}, { '23505': 'You already have a shift open' }));

// The attendant closes with a counted number and is told nothing about the
// variance. The owner sees it. That asymmetry is the whole point: a count you
// can adjust until it matches is not a count.
app.post('/shifts/close', { preHandler: [app.auth] }, withErrors(async (req, reply) => {
  const counted = Number(req.body?.counted_cash);
  if (!Number.isFinite(counted) || counted < 0) {
    return reply.code(400).send({ error: 'Enter the cash you counted' });
  }
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE shift SET closed_at = now(), counted_cash = $2, close_note = $3
        WHERE staff_id = $1 AND closed_at IS NULL RETURNING id`,
      [req.staff.id, counted, req.body?.note || null]);
    if (!rows.length) throw Object.assign(new Error('No shift is open'), { code: 'P0001' });
    return { closed: true, shift_id: rows[0].id };
  });
}));

// Lets the phone check "do I already have a shift open?" before nagging for
// an opening float on every login.
app.get('/shifts/current', { preHandler: [app.auth] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `SELECT id, opened_at, opening_float FROM shift
        WHERE staff_id = $1 AND closed_at IS NULL`,
      [req.staff.id]);
    return { open: rows.length > 0, shift: rows[0] || null };
  });
}));

app.get('/shifts', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => ({
    shifts: (await c.query(
      `SELECT * FROM v_shift_reconciliation ORDER BY opened_at DESC LIMIT 60`)).rows,
  }));
}));

/* -------------------------------------------------------------- owner reads */

app.get('/dashboard', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => {
    // A single connection can only run one query at a time; pg only warns
    // about it today (via Promise.all) rather than failing, but that's not
    // a guarantee. Run them one after another on this connection instead.
    // Recurring bills (rent, WiFi ...) are stamped out lazily: there is no scheduler, so the
    // owner opening this screen brings the shop up to date. Idempotent, so repeats are harmless.
    await c.query(`SELECT sp_generate_recurring_bills()`);
    const pnl    = await c.query(`SELECT * FROM v_month_pnl LIMIT 13`);
    const stock  = await c.query(`SELECT COALESCE(SUM(stock_value_cost),0) cost,
                                          COALESCE(SUM(stock_value_retail),0) retail
                                     FROM v_stock_on_hand WHERE active`);
    const slow   = await c.query(`SELECT name, on_hand, days_of_cover, sell_through_pct, stock_value_cost
                                     FROM v_product_velocity
                                    WHERE on_hand > 0 AND (days_of_cover IS NULL OR days_of_cover > 90)
                                    ORDER BY stock_value_cost DESC`);
    const debt   = await c.query(`SELECT * FROM v_debtors`);
    const bills  = await c.query(`SELECT * FROM bill WHERE paid_at IS NULL ORDER BY due_date`);
    // Templates still charging (not stopped, or stopped with their last month still ahead).
    const recurring = await c.query(
      `SELECT t.* FROM bill_template t
        WHERE t.end_period IS NULL
           OR t.end_period >= date_trunc('month', now() AT TIME ZONE
                (SELECT timezone FROM shop WHERE id = current_shop()))::date
        ORDER BY lower(t.name)`);
    const shrink = await c.query(`SELECT * FROM v_shrinkage LIMIT 20`);
    return {
      months: pnl.rows,
      stock: stock.rows[0],
      slow_movers: slow.rows,
      capital_stuck: slow.rows.reduce((t, r) => t + Number(r.stock_value_cost), 0),
      debtors: debt.rows,
      unpaid_bills: bills.rows,
      recurring_bills: recurring.rows,
      shrinkage: shrink.rows,
    };
  });
}));

/* The day summary: one Nairobi calendar day of sales, money in and voids.
 * All of it is computed by fn_day_summary (11_shop_day.sql), which is granted
 * to gt_owner only, so even a mistake in this route cannot show an attendant
 * a figure. `date` is optional and defaults to today in Africa/Nairobi. */
const DAY_RE = /^\d{4}-\d{2}-\d{2}$/;
function validDay(s) {
  if (typeof s !== 'string' || !DAY_RE.test(s)) return false;
  const year = Number(s.slice(0, 4));
  const d = new Date(`${s}T00:00:00Z`);
  // toISOString round-trip rejects 2026-02-30 and 2026-13-01.
  return year >= 2000 && year <= 2100 && !Number.isNaN(d.getTime()) && d.toISOString().slice(0, 10) === s;
}

app.get('/day/summary', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const date = req.query?.date ?? null;
  if (date !== null && !validDay(date)) {
    return reply.code(400).send({ error: 'Enter the date as YYYY-MM-DD' });
  }
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(`SELECT fn_day_summary($1::date) AS summary`, [date]);
    // NULL means the database itself decided this caller is not an owner.
    if (!rows[0]?.summary) return reply.code(403).send({ error: 'Only the owner can do that' });
    reply.header('Cache-Control', 'no-store');
    return rows[0].summary;
  });
}));

/* The owner's day lists: the sales of one day (with a Void button in the app) and
 * the cash taken out of the till that day. Day edges come from the shop's own
 * timezone, the same as fn_day_summary. Owner only. */
const DAY_WINDOW = `WITH z AS (SELECT timezone AS tz FROM shop WHERE id = current_shop()),
     d AS (SELECT COALESCE($1::date, (now() AT TIME ZONE z.tz)::date) AS day, z.tz FROM z)`;

app.get('/day/sales', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const date = req.query?.date ?? null;
  if (date !== null && !validDay(date)) return reply.code(400).send({ error: 'Enter the date as YYYY-MM-DD' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `${DAY_WINDOW}
       SELECT v.sale_id, v.occurred_at, v.status, v.customer_name, v.total, v.paid, v.discount, sa.discount_reason, st.name AS staff_name,
              COALESCE((SELECT SUM(p.amount) FROM payment p WHERE p.sale_id = v.sale_id AND p.method = 'cash'), 0) AS cash_paid,
              (SELECT string_agg(pr.name || ' x' || l.qty, ', ' ORDER BY pr.name)
                 FROM sale_line l JOIN product pr ON pr.id = l.product_id WHERE l.sale_id = v.sale_id) AS items
         FROM d, v_sale_totals v
         JOIN sale sa ON sa.id = v.sale_id
         JOIN staff st ON st.id = v.staff_id
        WHERE v.occurred_at >= d.day::timestamp AT TIME ZONE d.tz
          AND v.occurred_at <  (d.day + 1)::timestamp AT TIME ZONE d.tz
        ORDER BY v.occurred_at DESC
        LIMIT 100`, [date]);
    reply.header('Cache-Control', 'no-store');
    return { rows };
  });
}));

app.get('/day/cash-out', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const date = req.query?.date ?? null;
  if (date !== null && !validDay(date)) return reply.code(400).send({ error: 'Enter the date as YYYY-MM-DD' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `${DAY_WINDOW}
       SELECT c.id, c.amount, c.reason, c.note, c.sale_id, c.occurred_at, c.created_at, st.name AS staff_name,
              -- entered after that day's count was taken: the owner should look twice at these
              COALESCE(c.created_at > sdy.counted_at, false) AS after_count
         FROM d CROSS JOIN cash_out c
         JOIN staff st ON st.id = c.staff_id
         LEFT JOIN shop_day sdy ON sdy.shop_id = c.shop_id AND sdy.day = (c.occurred_at AT TIME ZONE d.tz)::date
        WHERE c.occurred_at >= d.day::timestamp AT TIME ZONE d.tz
          AND c.occurred_at <  (d.day + 1)::timestamp AT TIME ZONE d.tz
        ORDER BY c.occurred_at DESC`, [date]);
    reply.header('Cache-Control', 'no-store');
    return { rows };
  });
}));

/* The owner enters or corrects the count for a day (attendants count through the
 * /sync day_count op instead, once per day, and are told nothing back). A
 * correction is audited in the database. */
app.post('/day/count', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const date = req.body?.date ?? null;
  if (date !== null && !validDay(date)) return reply.code(400).send({ error: 'Enter the date as YYYY-MM-DD' });
  const counted = Number(req.body?.counted_cash);
  if (req.body?.counted_cash === '' || req.body?.counted_cash == null || !Number.isFinite(counted) || counted < 0) {
    return reply.code(400).send({ error: 'Enter the cash you counted' });
  }
  return await asStaff(req.staff, async c => {
    await c.query(`SELECT sp_record_day_count(gen_random_uuid(), $1, now(), $2::date)`, [counted, date]);
    return { recorded: true };
  });
}));

/* Owner reports (15_reports.sql, 17_report_paywall.sql). Everything is computed and gated by
 * fn_report, which is granted to gt_owner alone; NULL means the database refused the caller.
 * Day, week and month are free. A quarter, half-year or year comes back as { locked: true, ... }
 * unless the shop has a DAY PASS: one KES 100 M-Pesa payment, approved by the operator, opens every
 * paid report until midnight (shop time) of the day it was approved.
 * REPORT_PAY_TO is free text telling the owner where to send the money (e.g. "Till 123456,
 * GentsThriftKe"); it lives in the environment so the operator can change it without a code change. */
const REPORT_GRANULARITIES = ['day', 'week', 'month', 'quarter', 'half', 'year'];
/* In UAT the live REPORT_PAY_TO is deliberately ignored, even if someone copies the
 * production variables across: a prospect trying the paywall must never be shown the
 * real till number. UAT_REPORT_PAY_TO can override the demo wording. */
const UAT_PAY_TEXT = 'DEMO ONLY: do not send real money. Enter any 10 letters or numbers (for example DEMO123456) '
  + 'and the demo operator will approve it.';
function payInstructions() {
  if (ENV.isUat) return process.env.UAT_REPORT_PAY_TO?.trim() || UAT_PAY_TEXT;
  return process.env.REPORT_PAY_TO?.trim() || null;
}
app.get('/reports', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const g = req.query?.granularity;
  const date = req.query?.date ?? null;
  if (typeof g !== 'string' || !REPORT_GRANULARITIES.includes(g)) {
    return reply.code(400).send({ error: 'Pick day, week, month, quarter, half-year or year' });
  }
  if (date !== null && !validDay(date)) return reply.code(400).send({ error: 'Enter the date as YYYY-MM-DD' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(`SELECT fn_report($1::text, $2::date) AS report`, [g, date]);
    const report = rows[0]?.report;
    if (!report) return reply.code(403).send({ error: 'Only the owner can do that' });
    if (report.locked) report.pay = { instructions: payInstructions() };
    reply.header('Cache-Control', 'no-store');
    return report;
  });
}));

app.post('/reports/purchase', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const code = req.body?.mpesa_code;
  if (typeof code !== 'string' || !/^[A-Za-z0-9]{10}$/.test(code.trim())) {
    return reply.code(400).send({ error: 'Enter the 10-character M-Pesa code from your payment message' });
  }
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(`SELECT sp_request_report($1::text) AS r`, [code]);
    reply.code(201);
    return rows[0].r;
  });
}));

/* Operator page: approve or reject the KES 100 day-pass payments from a phone.
 * This is for the app operator only (not shop owners). Everything is guarded by one long secret key,
 * sent in the x-operator-key header and checked again inside the database (18_operator_web.sql); only its
 * bcrypt hash is stored. The API still never holds the admin database URL. Wrong keys are throttled by
 * address, and every answer is marked no-store so nothing about payments is cached. */
app.get('/operator', async (req, reply) => {
  try {
    const html = await readFile(path.join(__dirname, 'operator.html'), 'utf8');
    return reply.type('text/html; charset=utf-8').header('Cache-Control', 'no-store').header('X-Robots-Tag', 'noindex, nofollow').send(markPage(html, ENV));
  } catch (e) {
    req.log.error(e, 'operator page is missing');
    return reply.code(404).send({ error: 'Operator page is not installed' });
  }
});

async function withOperatorKey(req, reply, fn) {
  reply.header('Cache-Control', 'no-store');
  const who = `operator:${req.ip}`;
  const wait = throttle(who);
  if (wait) return reply.code(429).send({ error: `Too many wrong keys. Wait ${Math.ceil(wait / 60)} minutes.` });
  const key = req.headers['x-operator-key'];
  if (typeof key !== 'string' || key.length < 8 || key.length > 80) {
    noteFailure(who);
    return reply.code(401).send({ error: 'Enter the operator key' });
  }
  try {
    const out = await fn(key);
    attempts.delete(who);
    return out;
  } catch (e) {
    if (e.code === '42501') { noteFailure(who); return reply.code(401).send({ error: 'That operator key was not accepted' }); }
    req.log.error(e);
    const h = toHttp(e);
    return reply.code(h.status).send({ error: h.message });
  }
}

app.get('/operator/reports', async (req, reply) =>
  withOperatorKey(req, reply, async key => (await pool.query('SELECT sp_operator_report_list($1::text) AS r', [key])).rows[0].r));

app.post('/operator/reports/:id', async (req, reply) => {
  if (!UUID.test(req.params.id)) return reply.code(400).send({ error: 'That payment is not valid' });
  const approve = req.body?.approve;
  const note = typeof req.body?.note === 'string' ? req.body.note.trim().slice(0, 300) : '';
  if (typeof approve !== 'boolean') return reply.code(400).send({ error: 'Say whether to approve or reject' });
  if (!approve && !note) return reply.code(400).send({ error: 'Say why it is being rejected' });
  return withOperatorKey(req, reply, async key =>
    (await pool.query('SELECT sp_operator_report_decide($1::text, $2::uuid, $3::boolean, $4::text) AS r', [key, req.params.id, approve, note || null])).rows[0].r);
});

/* Shop settings: report email, opening float, opening/closing time, trading days.
 * Owners are read-only on the shop table, so a change goes through the
 * owner-only function sp_update_shop_settings (12_shop_settings.sql), which
 * validates again in the database. The checks here just give quick, plain errors. */
const TIME_RE  = /^([01]\d|2[0-3]):[0-5]\d$/;
const EMAIL_RE = /^[^@\s,;<>"]+@[^@\s,;<>"]+\.[^@\s,;<>"]+$/;

app.get('/shop/settings', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) =>
  asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `SELECT name, report_email, default_float, timezone, trading_days,
              to_char(open_time,'HH24:MI') AS open_time, to_char(close_time,'HH24:MI') AS close_time
         FROM shop WHERE id = current_shop()`);
    reply.header('Cache-Control', 'no-store');
    return rows[0];
  })));

app.put('/shop/settings', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const b = req.body || {};
  const email = b.report_email == null ? '' : String(b.report_email).trim();
  const flt = Number(b.default_float);
  const days = Array.isArray(b.trading_days) ? b.trading_days.map(Number) : [];
  if (email && !EMAIL_RE.test(email)) return reply.code(400).send({ error: 'Enter one valid email address' });
  if (!Number.isFinite(flt) || flt < 0) return reply.code(400).send({ error: 'The opening float must be 0 or more' });
  if (!TIME_RE.test(b.open_time || '') || !TIME_RE.test(b.close_time || '') || b.close_time <= b.open_time) {
    return reply.code(400).send({ error: 'Closing time must be after opening time' });
  }
  if (!days.length || days.some(d => !Number.isInteger(d) || d < 1 || d > 7)) {
    return reply.code(400).send({ error: 'Pick at least one trading day' });
  }
  return asStaff(req.staff, async c => (await c.query(
    `SELECT sp_update_shop_settings($1,$2,$3::time,$4::time,$5::int[]) AS s`,
    [email || null, flt, b.open_time, b.close_time, days])).rows[0].s);
}));

/* Shop logo (16_shop_logo.sql). Stored in Postgres; the browser shrinks the picture before
 * upload. PNG, JPEG or WebP only (never SVG: it can carry scripts). This route alone sets a
 * 400 KB body limit, since a 256 KB image is about 350 KB of base64. Reading it is open to
 * every signed-in role of the shop (it is branding); changing it is owner only. */
const LOGO_MAX = 256 * 1024;
const LOGO_TYPES = {
  'image/png':  b => b.length > 8  && b.subarray(0, 8).equals(Buffer.from('89504e470d0a1a0a', 'hex')),
  'image/jpeg': b => b.length > 3  && b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff,
  'image/webp': b => b.length > 12 && b.toString('latin1', 0, 4) === 'RIFF' && b.toString('latin1', 8, 12) === 'WEBP',
};

app.get('/shop/logo', { preHandler: [app.auth] }, withErrors(async (req, reply) =>
  asStaff(req.staff, async c => {
    reply.header('Cache-Control', 'private, no-cache');
    return (await c.query('SELECT fn_shop_logo() AS logo')).rows[0].logo;
  })));

app.put('/shop/logo', { preHandler: [app.auth, app.ownerOnly], bodyLimit: 400_000 }, withErrors(async (req, reply) => {
  const type = req.body?.content_type;
  const b64 = req.body?.data_base64;
  if (typeof type !== 'string' || !LOGO_TYPES[type]) return reply.code(400).send({ error: 'Use a PNG, JPEG or WebP picture' });
  if (typeof b64 !== 'string' || !/^[A-Za-z0-9+/]+={0,2}$/.test(b64)) return reply.code(400).send({ error: 'That picture could not be read' });
  const buf = Buffer.from(b64, 'base64');
  if (buf.length > LOGO_MAX) return reply.code(400).send({ error: 'That picture is too big. Choose a smaller one' });
  if (!LOGO_TYPES[type](buf)) return reply.code(400).send({ error: `That file is not a real ${type.split('/')[1].toUpperCase()} picture` });
  return asStaff(req.staff, async c => (await c.query('SELECT sp_set_shop_logo($1, $2) AS r', [type, buf])).rows[0].r);
}));

app.delete('/shop/logo', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) =>
  asStaff(req.staff, async c => (await c.query('SELECT sp_remove_shop_logo() AS r')).rows[0].r)));

app.post('/sales/:id/void', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const reason = (req.body?.reason || '').trim();
  if (!reason) return reply.code(400).send({ error: 'Say why it is being voided' });
  // Optional: cash handed back to the customer from the till. It is recorded as a
  // cash-out on the day it happened so the day's expected cash stays honest.
  let refund = null;
  if (req.body?.refund_cash != null) {
    refund = Number(req.body.refund_cash);
    if (!Number.isFinite(refund) || refund < 0) return reply.code(400).send({ error: 'Enter a valid refund amount' });
  }
  return await asStaff(req.staff, async c => {
    await c.query(`SELECT sp_void_sale($1,$2,$3,$4)`, [req.params.id, req.staff.id, reason, refund > 0 ? refund : null]);
    return { voided: true };
  });
}));

app.get('/products', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => ({
    products: (await c.query(
      `SELECT id, name, category, sell_price, active FROM product ORDER BY name`)).rows,
  }));
}));

app.patch('/products/:id/active', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const active = !!req.body?.active;
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE product SET active = $2 WHERE id = $1
       RETURNING id, name, active`,
      [req.params.id, active]);
    if (!rows.length) return reply.code(404).send({ error: 'No such product' });
    return rows[0];
  });
}));

app.patch('/products/:id/price', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const price = Number(req.body?.sell_price);
  if (!Number.isFinite(price) || price < 0) return reply.code(400).send({ error: 'Enter a valid price' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE product SET sell_price=$2 WHERE id=$1 RETURNING id, name, sell_price`,
      [req.params.id, price]);
    if (!rows.length) return reply.code(404).send({ error: 'No such product' });
    return rows[0];
  });
}));

// Attendant write-offs land here for the owner to approve or refuse (GT-UAT-004).
// Nothing else can see this list -- it's owner-only, same as cost prices.
app.get('/writeoffs/pending', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  return await asStaff(req.staff, async c => ({
    requests: (await c.query(
      `SELECT r.id, r.qty, r.note, r.requested_at, p.name AS product_name, s.name AS staff_name
         FROM writeoff_request r
         JOIN product p ON p.id = r.product_id
         JOIN staff s ON s.id = r.requested_by
        WHERE r.status = 'pending'
        ORDER BY r.requested_at`)).rows,
  }));
}));

app.post('/writeoffs/:id/decide', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  if (typeof req.body?.approve !== 'boolean') return reply.code(400).send({ error: 'Say approve: true or false' });
  const note = typeof req.body?.note === 'string' ? req.body.note.trim().slice(0, 500) : null;
  return await asStaff(req.staff, async c => {
    await c.query(`SELECT sp_decide_writeoff($1,$2,$3,$4)`, [req.params.id, req.staff.id, req.body.approve, note || null]);
    return { decided: true };
  });
}));

app.post('/bills', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const { name, amount, due_date } = req.body || {};
  if (!name || !due_date) return reply.code(400).send({ error: 'Name and due date are needed' });
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `INSERT INTO bill (period, name, amount, due_date)
       VALUES (date_trunc('month',$3::date)::date,$1,$2,$3) RETURNING *`,
      [name, amount ?? 0, due_date]);
    return rows[0];
  });
}, { '23505': 'That bill is already recorded for the month' }));

// Optional body {amount}: the real amount paid. Needed for bills that change each month
// (WiFi, electricity), which are generated as an estimate. No body = pay the amount shown.
app.post('/bills/:id/paid', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  let amount = null;
  if (req.body?.amount != null && req.body.amount !== '') {
    amount = Number(req.body.amount);
    if (!Number.isFinite(amount) || amount < 0) return reply.code(400).send({ error: 'Enter a valid amount' });
  }
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(
      `UPDATE bill SET paid_at = now(), paid_by = $2, amount = COALESCE($3::numeric, amount),
                       amount_estimated = false
        WHERE id = $1 AND paid_at IS NULL
       RETURNING id, name, amount`, [req.params.id, req.staff.id, amount]);
    if (!rows.length) return reply.code(409).send({ error: 'Already marked paid' });
    return rows[0];
  });
}));

/* -------------------------------------------------------------- recurring bills
 * A template (27_recurring_bills.sql) that stamps out one ordinary bill per period.
 * Writes go only through the owner-checked SQL functions; these routes just turn the
 * body into plain arguments and give plain 400s before Postgres has to refuse anything. */

// 'YYYY-MM' or 'YYYY-MM-DD' -> 'YYYY-MM-01'. Only the month matters (the day is ignored),
// which also sidesteps JS rolling '2026-02-31' over into March.
function monthStart(value) {
  const m = /^(\d{4})-(\d{2})(?:-\d{2})?$/.exec(String(value ?? '').trim());
  if (!m || Number(m[2]) < 1 || Number(m[2]) > 12) return null;
  return `${m[1]}-${m[2]}-01`;
}

function readTemplateBody(body) {
  const name = typeof body?.name === 'string' ? body.name.trim() : '';
  if (!name) return { error: 'Enter a bill name' };
  const amount = body?.amount == null || body.amount === '' ? 0 : Number(body.amount);
  if (!Number.isFinite(amount) || amount < 0) return { error: 'Enter a valid amount' };
  const dueDay = Number(body?.due_day);
  if (!Number.isInteger(dueDay) || dueDay < 1 || dueDay > 31) return { error: 'Pick a due day between 1 and 31' };
  return { name, amount, varies: body?.amount_varies === true, dueDay };
}

const TEMPLATE_NAME_TAKEN = { '23505': 'Another bill already uses that name' };

app.post('/bill-templates', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const t = readTemplateBody(req.body);
  if (t.error) return reply.code(400).send({ error: t.error });
  const everyN = req.body?.every_n_months == null ? 1 : Number(req.body.every_n_months);
  if (!Number.isInteger(everyN) || everyN < 1 || everyN > 12) return reply.code(400).send({ error: 'Repeat every 1 to 12 months' });
  let start = null;
  if (req.body?.start_month != null && req.body.start_month !== '') {
    start = monthStart(req.body.start_month);
    if (!start) return reply.code(400).send({ error: 'That month is not valid' });
  }
  return await asStaff(req.staff, async c => {
    const { rows } = await c.query(`SELECT sp_create_bill_template($1,$2,$3,$4,$5,$6::date) AS id`,
      [t.name, t.amount, t.varies, t.dueDay, everyN, start]);
    return { id: rows[0].id };
  });
}, TEMPLATE_NAME_TAKEN));

app.patch('/bill-templates/:id', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  const t = readTemplateBody(req.body);
  if (t.error) return reply.code(400).send({ error: t.error });
  return await asStaff(req.staff, async c => {
    await c.query(`SELECT sp_update_bill_template($1,$2,$3,$4,$5)`, [req.params.id, t.name, t.amount, t.varies, t.dueDay]);
    return { updated: true };
  });
}, TEMPLATE_NAME_TAKEN));

// Optional body {last_month}: the last month to charge. Default: this month's bill is the last.
app.post('/bill-templates/:id/end', { preHandler: [app.auth, app.ownerOnly] }, withErrors(async (req, reply) => {
  let last = null;
  if (req.body?.last_month != null && req.body.last_month !== '') {
    last = monthStart(req.body.last_month);
    if (!last) return reply.code(400).send({ error: 'That month is not valid' });
  }
  return await asStaff(req.staff, async c => {
    await c.query(`SELECT sp_end_bill_template($1,$2::date)`, [req.params.id, last]);
    return { ended: true };
  });
}));

app.get('/health', async () => {
  await pool.query('SELECT 1');
  // Production's answer is unchanged; UAT also says which environment answered.
  return ENV.isUat ? { ok: true, at: new Date().toISOString(), env: ENV.name }
                   : { ok: true, at: new Date().toISOString() };
});

/* -------------------------------------------------------------- dev helpers
 * Small, explicitly opt-in endpoints to help local development when direct
 * DB access from helper scripts is not available. Protected by DEBUG_SECRET
 * and restricted to requests originating from localhost only.
 */
if (process.env.DEBUG_SECRET && !ENV.isUat) {   // never in UAT: assertSafeToStart refuses it too
  app.post('/debug/reset-owner', async (req, reply) => {
    const secret = req.headers['x-debug-secret'] || req.query.debug_secret;
    const remote = req.ip || req.socket.remoteAddress || '';
    if (secret !== process.env.DEBUG_SECRET) return reply.code(403).send({ error: 'Bad secret' });
    // Accept connections only from the loopback interface for safety.
    if (!['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(remote)) {
      return reply.code(403).send({ error: 'Local requests only' });
    }
    const phone = String(req.body?.phone || '').trim();
    if (!phone) return reply.code(400).send({ error: 'Provide the phone number to reset' });
    try {
      // staff has row-level security scoped to an authenticated session this
      // route deliberately has none of, so the reset goes through a narrow
      // SECURITY DEFINER function rather than a bare UPDATE (which would
      // silently match zero rows under RLS and give a false "success").
      const { rows } = await pool.query('SELECT * FROM fn_debug_reset_pin($1)', [phone]);
      if (!rows.length) return reply.code(404).send({ error: 'No staff with that phone number' });
      return { ok: true, message: `PIN reset to 1234 for ${rows[0].name} (${rows[0].role})` };
    } catch (e) {
      req.log.error(e);
      return reply.code(500).send({ error: e.message });
    }
  });
}

/* -------------------------------------------------------------- lifecycle */

const close = async () => { app.log.info('shutting down'); await app.close(); await pool.end(); process.exit(0); };
process.on('SIGTERM', close);
process.on('SIGINT', close);

/* Production starts exactly as before. UAT first proves it is not connected to the
 * live database (lib/environment.js) and exits before listening if anything is off.
 *
 * GT-SEC-005: the /debug/reset-owner route (below) is deliberately available outside
 * UAT too, for local development convenience -- but it must never run on a live
 * Render service. RENDER is injected automatically by Render on every service it
 * hosts and is never set on a laptop, so this closes the live-exposure risk without
 * touching local dev, which stays exactly as it works today. */
function whenSafe(start) {
  if (process.env.RENDER && !ENV.isUat && process.env.DEBUG_SECRET) {
    console.error('DEBUG_SECRET must never be set on a live Render service.');
    process.exit(1);
  }
  if (!ENV.isUat) return start();
  assertSafeToStart(ENV, pool).then(
    r => { app.log.warn({ uat: r }, `${ENV.label}: safety checks passed, this is NOT the live shop`); start(); },
    e => { app.log.fatal(e.message); console.error(e.message); process.exit(1); });
}

if (require.main === module) whenSafe(() => {
  const listenOpts = { port: PORT, host: '0.0.0.0' };

  if (SSL_PFX) {
    const fs = require('fs');
    listenOpts.https = {
      pfx: fs.readFileSync(SSL_PFX),
      passphrase: SSL_PFX_PW || undefined
    };
  } else if (SSL_KEY && SSL_CERT) {
    const fs = require('fs');
    listenOpts.https = {
      key: fs.readFileSync(SSL_KEY),
      cert: fs.readFileSync(SSL_CERT)
    };
  }

  if (listenOpts.https) {
    // Start Fastify on an internal HTTP port and expose an HTTPS proxy on the
    // public port. This avoids issues with platform https plumbing and lets us
    // present a PFX on Windows reliably.
    const httpsOpts = listenOpts.https;
    const baseInternal = Number(process.env.INTERNAL_PORT || (PORT + 1));
    const maxTries = 8;
    app.log.info('Starting internal HTTP server for Fastify', { basePort: baseInternal, maxTries });

    // Try to bind Fastify to an internal loopback port; if it's in use try
    // a few nearby ports before giving up. This prevents EADDRINUSE when a
    // stale process left the port occupied.
    (async function tryStartInternal() {
      const http = require('http');
      const https = require('https');
      let internalPort = baseInternal;
      let started = false;
      for (let attempt = 0; attempt < maxTries; attempt++, internalPort++) {
        try {
          // eslint-disable-next-line no-await-in-loop
          await app.listen({ port: internalPort, host: '127.0.0.1' });
          app.log.info('Server listening at', { internalPort });
          started = true;
          break;
        } catch (err) {
          if (err && err.code === 'EADDRINUSE') {
            app.log.warn({ port: internalPort }, 'Internal port in use, trying next');
            // try next port
            // eslint-disable-next-line no-continue
            continue;
          }
          app.log.error(err, 'Failed to start internal server');
          process.exit(1);
        }
      }
      if (!started) {
        app.log.error({ baseInternal, maxTries }, 'Unable to bind any internal port');
        process.exit(1);
      }

      // internalPort is now bound; create the HTTPS proxy that forwards to it
      const proxy = (req, res) => {
        const opts = {
          hostname: '127.0.0.1',
          port: internalPort,
          path: req.url,
          method: req.method,
          headers: req.headers,
        };
        const p = http.request(opts, pres => {
          res.writeHead(pres.statusCode, pres.headers);
          pres.pipe(res, { end: true });
        });
        p.on('error', err => { app.log.error(err); res.writeHead(502); res.end('Bad gateway'); });
        req.pipe(p, { end: true });
      };

      const server = https.createServer(httpsOpts, proxy);
      server.on('error', err => {
        if (err && err.code === 'EADDRINUSE') {
          app.log.error({ port: PORT }, 'Public HTTPS port already in use — pick another PORT or stop the conflicting process');
          process.exit(1);
        }
        app.log.error(err, 'HTTPS proxy failed');
        process.exit(1);
      });
      server.listen(PORT, '0.0.0.0', () => {
        app.log.info('HTTPS proxy listening', { port: PORT });
      });
    }());
  } else {
    app.log.info('Starting without HTTPS (HTTP)');
    app.listen(listenOpts)
       .catch(e => { app.log.error(e); process.exit(1); });
  }
});
module.exports = { app, pool, asStaff };

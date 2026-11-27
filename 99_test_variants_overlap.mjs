#!/usr/bin/env node
/* ---------------------------------------------------------------------------
 * Two saves at the same moment must not create the same variant twice (32_variants.sql).
 * This needs two connections, so a single psql script cannot test it.
 *
 *   DATABASE_URL=postgres://...@127.0.0.1:5432/postgres node 99_test_variants_overlap.mjs
 *
 * It SAVES rows (a probe shop with its products), so it only runs against a database on
 * this computer, such as CI's throwaway server. It refuses anything else.
 * Output lines starting FAIL are failures, and the exit code is 1.
 * ------------------------------------------------------------------------- */

import pg from 'pg';

const url = process.env.DATABASE_URL || '';
let host = '';
try { host = new URL(url).hostname; } catch { /* handled below */ }
if (!['127.0.0.1', 'localhost'].includes(host)) {
  console.error('REFUSED: DATABASE_URL must point at a throwaway database on this computer (127.0.0.1 or localhost).');
  process.exit(2);
}

const connect = async () => { const c = new pg.Client({ connectionString: url }); await c.connect(); return c; };
const one = async (c, sql, p) => (await c.query(sql, p)).rows[0];
let failed = 0;
const check = (label, passed, detail = '') => {
  console.log(`${passed ? 'PASS' : 'FAIL'}  ${label}${passed ? '' : `  ${detail}`}`);
  if (!passed) failed++;
};

const [admin, first, second] = [await connect(), await connect(), await connect()];
try {
  const shop = (await one(admin, `INSERT INTO shop (name) VALUES ('Overlap Probe ' || gen_random_uuid()) RETURNING id`)).id;
  const owner = (await one(admin,
    `INSERT INTO staff (name, phone, role, pin_hash, shop_id)
     VALUES ('Probe Owner', '2547' || lpad((random() * 99999999)::int::text, 8, '0'), 'owner', crypt('1234', gen_salt('bf')), $1)
     RETURNING id`, [shop])).id;
  await admin.query('SELECT fn_seed_standard_options($1)', [shop]);
  const size = (await one(admin, `SELECT id FROM option_type WHERE shop_id = $1 AND name = 'Size (letters)'`, [shop])).id;
  const large = (await one(admin, `SELECT id FROM option_value WHERE option_type_id = $1 AND label = 'L'`, [size])).id;

  const product = async (name) => {
    const id = (await one(admin, `INSERT INTO product (shop_id, name, category, sell_price) VALUES ($1, $2, 'Probe', 100) RETURNING id`, [shop, name])).id;
    await admin.query(`INSERT INTO product_option (shop_id, product_id, option_type_id, kind) VALUES ($1, $2, $3, 'size')`, [shop, id, size]);
    return id;
  };
  // the way the app works: one transaction, acting as the shop owner
  const startLargeVariant = async (c, productId) => {
    await c.query('BEGIN');
    await c.query(`SELECT set_config('app.staff_id', $1, true)`, [owner]);
    await c.query('SET LOCAL ROLE gt_owner');
    const v = (await one(c, `INSERT INTO variant (product_id, sell_price) VALUES ($1, 100) RETURNING id`, [productId])).id;
    await c.query(`INSERT INTO variant_option_value (variant_id, product_id, option_type_id, option_value_id) VALUES ($1, $2, $3, $4)`,
      [v, productId, size, large]);
  };
  const largeCount = async (productId) => (await one(admin,
    `SELECT count(*)::int AS n FROM variant v JOIN variant_option_value x ON x.variant_id = v.id
      WHERE v.product_id = $1 AND v.active AND x.option_value_id = $2`, [productId, large])).n;

  // 1. both saves run their checks before either has finished (the dangerous overlap, made certain)
  {
    const p = await product('Overlap, forced');
    await startLargeVariant(first, p);
    await first.query('SET CONSTRAINTS ALL IMMEDIATE');      // the first save's checks have run; it has not committed
    await startLargeVariant(second, p);
    let finished = false;
    const checking = second.query('SET CONSTRAINTS ALL IMMEDIATE')
      .then(() => 'accepted', (e) => e.code).finally(() => { finished = true; });
    await new Promise((r) => setTimeout(r, 700));
    check('the second save waits for the first', !finished);
    await first.query('COMMIT');
    const result = await checking;
    check('then it is refused as a duplicate', result === '23505', `(got ${result})`);
    await second.query(result === 'accepted' ? 'COMMIT' : 'ROLLBACK');
    check('only one size L exists', await largeCount(p) === 1, `(found ${await largeCount(p)})`);
  }

  // 2. ordinary commits sent together, many times over
  {
    const rounds = 50;
    let doubled = 0, neither = 0;
    for (let i = 0; i < rounds; i++) {
      const p = await product(`Overlap, round ${i}`);
      await startLargeVariant(first, p);
      await startLargeVariant(second, p);
      await Promise.all([first, second].map((c) => c.query('COMMIT').catch(() => c.query('ROLLBACK'))));
      const n = await largeCount(p);
      if (n > 1) doubled++;
      if (n < 1) neither++;
    }
    check(`${rounds} pairs saved at the same moment: never two`, doubled === 0, `(two in ${doubled})`);
    check(`${rounds} pairs saved at the same moment: one always succeeds`, neither === 0, `(none in ${neither})`);
  }
} catch (e) {
  check('the overlap test ran to the end', false, `(${e.code || ''} ${e.message})`);
} finally {
  await Promise.all([admin, first, second].map((c) => c.end().catch(() => {})));
}
process.exit(failed ? 1 : 0);

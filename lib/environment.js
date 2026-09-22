/* ============================================================================
 * GentsThriftKe — which environment am I, and is it safe to start?
 *
 * One codebase serves both the live shop and the UAT / demo copy. Everything
 * that differs is switched by APP_ENV:
 *
 *   APP_ENV unset or "production"  -> the live system. Nothing in this file
 *                                     changes its behaviour; production reads
 *                                     no new variables and runs no new checks.
 *   APP_ENV = "uat"                -> the demo / onboarding / test copy. Before
 *                                     the server accepts a single request it
 *                                     proves it is NOT pointed at production
 *                                     (see assertSafeToStart below), then marks
 *                                     every page and response as UAT.
 *
 * Any other value refuses to start, so a typo can never silently fall back to
 * "production" behaviour on a demo box or vice versa.
 * ========================================================================== */

'use strict';

const KNOWN = ['production', 'uat'];

function readEnvironment(env = process.env) {
  const raw = (env.APP_ENV || '').trim().toLowerCase();
  const name = raw || 'production';
  if (!KNOWN.includes(name)) {
    throw new Error(`APP_ENV must be "production" or "uat" (or unset), not "${env.APP_ENV}".`);
  }
  const isUat = name === 'uat';
  return {
    name,
    isUat,
    label: isUat ? (env.UAT_LABEL || 'UAT · Demo').trim() : null,
    // Hosts that must never be reached from UAT. Put the live Neon host here
    // (e.g. ep-cool-name-123456.eu-central-1.aws.neon.tech). Comma separated.
    protectedHosts: String(env.PROTECTED_DB_HOSTS || '')
      .split(',').map(h => h.trim().toLowerCase()).filter(Boolean),
    demoLogins: isUat ? parseDemoLogins(env.UAT_DEMO_LOGINS) : [],
  };
}

/* "Owner:254799000001:1234,Attendant:254799000002:5678" -> [{label, phone, pin}]
 * Shown on the UAT sign-in screen so a prospect can try the app in one tap.
 * Only ever read when APP_ENV=uat. Malformed entries are dropped, not guessed. */
function parseDemoLogins(raw) {
  if (!raw) return [];
  return String(raw).split(',').map(s => s.trim()).filter(Boolean).map(entry => {
    const [label, phone, pin] = entry.split(':').map(p => (p || '').trim());
    if (!label || !/^\+?[0-9]{9,15}$/.test(phone || '') || !/^[0-9]{4,6}$/.test(pin || '')) return null;
    return { label: label.slice(0, 40), phone, pin };
  }).filter(Boolean).slice(0, 6);
}

function hostOf(url) {
  try { return new URL(url).hostname.toLowerCase(); } catch { return null; }
}

function isProtectedHost(url, protectedHosts) {
  const host = hostOf(url);
  if (!host) return false;
  return protectedHosts.some(p => host === p || host.endsWith(`.${p}`));
}

/* UAT start-up checks. Every one of them must pass or the process exits
 * before listening, so a mis-configured demo box never serves a request.
 *
 *  1. No production-only or dangerous variables are present.
 *  2. DATABASE_URL does not point at a protected (production) host.
 *  3. The database answers as the restricted gt_app role, never an owner.
 *  4. The database carries the UAT marker row (gt_uat.environment) that only uat/build-db.mjs
 *     writes. Production has no such table, so even a correct-looking URL to
 *     the live database fails here. This is the check that matters most: it
 *     does not rely on anyone typing the right host into PROTECTED_DB_HOSTS. */
async function assertSafeToStart(environment, pool, env = process.env) {
  if (!environment.isUat) return { checked: false };
  const problems = [];

  if (env.DEBUG_SECRET) problems.push('DEBUG_SECRET is set. The PIN-reset debug route must never run in UAT.');
  if (env.ADMIN_DATABASE_URL) problems.push('ADMIN_DATABASE_URL is set on the web service. The API never needs it; keep it off the service.');
  if (!environment.protectedHosts.length) problems.push('PROTECTED_DB_HOSTS is empty. Set it to the live database host so UAT can refuse it.');
  if (isProtectedHost(env.DATABASE_URL, environment.protectedHosts)) {
    problems.push(`DATABASE_URL points at a protected host (${hostOf(env.DATABASE_URL)}). That is production.`);
  }
  if (problems.length) return fail(problems);

  let who;
  try {
    ({ rows: [who] } = await pool.query('SELECT current_user AS usr, current_database() AS db'));
  } catch (e) {
    return fail([`Could not reach the UAT database: ${e.message}`]);
  }
  if (who.usr !== 'gt_app') problems.push(`Connected as "${who.usr}". UAT must connect as the restricted gt_app role.`);

  // Roles are server-wide: if another database here also grants gt_app, this UAT shares its
  // login roles with it (most likely production), and a UAT rebuild would break that one.
  try {
    const { rows: siblings } = await pool.query(`
      SELECT datname FROM pg_database
       WHERE NOT datistemplate AND datname <> current_database() AND datacl::text LIKE '%gt_app=%'`);
    if (siblings.length) {
      problems.push(`Another database on this server (${siblings.map(s => s.datname).join(', ')}) also uses gt_app. `
        + 'UAT must live on its own database server (a separate Neon project).');
    }
  } catch { /* pg_database is readable by every role; if not, the marker check below still applies */ }

  let marker = null;
  try {
    const { rows } = await pool.query('SELECT label, built_at FROM gt_uat.environment WHERE id');
    marker = rows[0] || null;
    if (!marker) problems.push('The gt_uat.environment marker table is empty.');
  } catch {
    problems.push('This database has no UAT marker (gt_uat.environment). It was not built by uat/build-db.mjs, '
      + 'so it is treated as production. Refusing to start.');
  }
  if (problems.length) fail(problems);
  return { checked: true, db: who.db, marker };
}

function fail(problems) {
  const err = new Error(`UAT safety check failed:\n  - ${problems.join('\n  - ')}`);
  err.problems = problems;
  throw err;
}

/* ------------------------------------------------------------ page marking
 * The UAT label is added to the HTML as it is served, so gentsthrift.html and
 * operator.html themselves are unchanged and production serves them byte for
 * byte as before. Colours come from each page's own --brass / --brass-bg
 * tokens, so the strip follows light and dark mode like the rest of the page. */

const esc = s => String(s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function bannerHtml(environment) {
  return `
  <style>
    .uat-strip { position: sticky; top: 0; z-index: 55; display: flex; align-items: center; justify-content: center; gap: 8px;
      padding: 6px 12px; background: var(--brass-bg); color: var(--brass); border-bottom: 2px solid var(--brass);
      font: 700 12px/1.3 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; letter-spacing: .04em; text-align: center; }
    .uat-strip b { white-space: nowrap; flex: none; padding: 1px 7px; border-radius: 999px; background: var(--brass); color: var(--brass-bg); letter-spacing: .08em; }
    .uat-demo { margin-top: 16px; padding: 12px; border: 1px dashed var(--brass); border-radius: 12px; background: var(--brass-bg); color: var(--ink); text-align: left; }
    .uat-demo p { margin: 0 0 8px; font-size: 13px; color: var(--brass); font-weight: 700; }
    .uat-demo div { display: flex; flex-wrap: wrap; gap: 8px; }
    .uat-demo button { flex: 1 1 140px; min-height: 40px; border: 1px solid var(--brass); border-radius: 10px; background: var(--card); color: var(--ink);
      font: 600 13px/1.2 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; cursor: pointer; }
    .uat-demo small { display: block; font-weight: 400; color: var(--muted); }
  </style>
  <div class="uat-strip" role="note" aria-label="Test environment"><b>${esc(environment.label)}</b>
    Practice copy with sample data. Nothing here touches a real shop.</div>`;
}

function demoLoginHtml(environment) {
  if (!environment.demoLogins.length) return '';
  const buttons = environment.demoLogins.map(d =>
    `<button type="button" data-uat-phone="${esc(d.phone)}" data-uat-pin="${esc(d.pin)}">${esc(d.label)}<small>${esc(d.phone)} · PIN ${esc(d.pin)}</small></button>`).join('');
  return `
      <div class="uat-demo"><p>Demo accounts, tap one to fill in the sign-in form</p><div>${buttons}</div></div>
      <script>
        document.querySelectorAll('[data-uat-phone]').forEach(function (b) {
          b.addEventListener('click', function () {
            var phone = document.getElementById('phone'), pin = document.getElementById('pin');
            if (phone) phone.value = b.getAttribute('data-uat-phone');
            if (pin) { pin.value = b.getAttribute('data-uat-pin'); pin.focus(); }
          });
        });
      </script>`;
}

/* Returns the page unchanged outside UAT. Each insertion targets a fixed,
 * existing marker in the page; if a marker is ever missing the page is still
 * served (with whatever markers were found) rather than failing. */
function markPage(html, environment, { withDemoLogins = false } = {}) {
  if (!environment.isUat) return html;
  let out = html
    .replace(/<title>/i, `<title>[${esc(environment.label)}] `)
    .replace(/<head>/i, '<head>\n  <meta name="robots" content="noindex, nofollow">')
    .replace(/<body([^>]*)>/i, m => `${m}${bannerHtml(environment)}`);
  if (withDemoLogins) {
    out = out.replace('</form>', `</form>${demoLoginHtml(environment)}`);
  }
  return out;
}

module.exports = { readEnvironment, assertSafeToStart, markPage, parseDemoLogins, isProtectedHost, hostOf };

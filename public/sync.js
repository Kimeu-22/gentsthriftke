/* GentsThriftKe phone sync client.
 *
 * This deliberately uses the browser's IndexedDB API directly.  The queue is
 * the source of truth for writes: a sale is durable before the UI says it is
 * complete, and a bad network response can never make us silently discard it.
 */

const DB_NAME = 'gents-thrift-ke';
const DB_VERSION = 1;
const AUTH_KEY = 'session';
const CATALOGUE_KEY = 'catalogue';

class AuthExpiredError extends Error {}

function requestResult(request) {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error || new Error('IndexedDB request failed'));
  });
}

function transaction(db, stores, mode, work) {
  return new Promise((resolve, reject) => {
    const tx = db.transaction(stores, mode);
    let value;
    tx.oncomplete = () => resolve(value);
    tx.onerror = () => reject(tx.error || new Error('IndexedDB transaction failed'));
    tx.onabort = () => reject(tx.error || new Error('IndexedDB transaction aborted'));
    try {
      value = work(tx);
    } catch (error) {
      tx.abort();
      reject(error);
    }
  });
}

function makeUuid() {
  if (globalThis.crypto?.randomUUID) return crypto.randomUUID();
  throw new Error('This browser does not support secure client UUIDs');
}

function backoffMs(attempts) {
  return Math.min(60_000, 1_000 * (2 ** Math.min(attempts, 6)));
}

export class SyncClient {
  constructor({ onState = () => {}, onMessage = () => {}, onAuthExpired = () => {} } = {}) {
    this.onState = onState;
    this.onMessage = onMessage;
    this.onAuthExpired = onAuthExpired;
    this.db = null;
    this.session = null;
    this.flushing = false;
    this.interval = null;
    this.handleOnline = () => {
      this.emitState();
      this.flush();
    };
    this.handleOffline = () => this.emitState();
  }

  async init() {
    this.db = await new Promise((resolve, reject) => {
      const request = indexedDB.open(DB_NAME, DB_VERSION);
      request.onupgradeneeded = () => {
        const db = request.result;
        if (!db.objectStoreNames.contains('auth')) db.createObjectStore('auth', { keyPath: 'key' });
        if (!db.objectStoreNames.contains('catalogue')) db.createObjectStore('catalogue', { keyPath: 'key' });
        if (!db.objectStoreNames.contains('outbox')) {
          const outbox = db.createObjectStore('outbox', { keyPath: 'client_uuid' });
          outbox.createIndex('created_at', 'created_at', { unique: false });
          outbox.createIndex('next_attempt_at', 'next_attempt_at', { unique: false });
        }
      };
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error || new Error('Could not open local storage'));
    });

    this.session = await transaction(this.db, ['auth'], 'readonly', tx =>
      requestResult(tx.objectStore('auth').get(AUTH_KEY)));
    window.addEventListener('online', this.handleOnline);
    window.addEventListener('offline', this.handleOffline);
    this.interval = window.setInterval(() => this.flush(), 15_000);
    this.emitState();
    if (this.session && navigator.onLine) this.flush();
    return this.session;
  }

  async close() {
    window.removeEventListener('online', this.handleOnline);
    window.removeEventListener('offline', this.handleOffline);
    if (this.interval) window.clearInterval(this.interval);
    this.interval = null;
    this.db?.close();
    this.db = null;
  }

  // Shared by authRequest and login: does the fetch, parses the body, throws a plain
  // Error on a network failure. Does NOT special-case 401 -- that meaning differs
  // between the two callers (an existing session going stale vs. a login attempt
  // that was simply refused), so each decides that for itself.
  async _rawRequest(path, options = {}) {
    const headers = new Headers(options.headers || {});
    // Only claim JSON when there is a body. This is tidiness, not the fix: the server now
    // accepts an empty JSON body (see the content-type parser in server.js), and that is what
    // protects phones still running a cached copy of this file. Keep the server parser.
    if (options.body != null) headers.set('content-type', 'application/json');
    if (this.session?.token) headers.set('authorization', `Bearer ${this.session.token}`);

    let response;
    try {
      response = await fetch(path, { ...options, headers });
    } catch (error) {
      error.isNetworkError = true;
      throw error;
    }

    const text = await response.text();
    let body = {};
    try { body = text ? JSON.parse(text) : {}; } catch { body = { error: text }; }
    return { response, body };
  }

  async authRequest(path, options = {}) {
    const { response, body } = await this._rawRequest(path, options);

    if (response.status === 401) {
      await this.logout({ notify: false });
      this.onAuthExpired();
      throw new AuthExpiredError(body.error || 'Your session expired, sign in again');
    }
    if (!response.ok) {
      const error = new Error(body.error || `Request failed (${response.status})`);
      error.status = response.status;
      error.body = body;
      throw error;
    }
    return body;
  }

  async login(phone, pin) {
    // Deliberately not authRequest(): a login attempt being refused (wrong PIN,
    // deactivated, locked out) is not a session expiring, and the caller needs the
    // server's real message (e.g. "You are no longer an attendant at this shop"),
    // not a generic "sign in again" -- see gentsthrift.html's login form handler.
    const { response, body: result } = await this._rawRequest('/auth/login', {
      method: 'POST',
      body: JSON.stringify({ phone: String(phone).trim(), pin: String(pin) }),
    });
    if (!response.ok) {
      const error = new Error(result.error || `Request failed (${response.status})`);
      error.status = response.status;
      throw error;
    }
    this.session = result;
    await transaction(this.db, ['auth'], 'readwrite', tx => {
      tx.objectStore('auth').put({ key: AUTH_KEY, ...result });
    });
    this.emitState();
    try {
      await this.refreshCatalogue();
    } catch (error) {
      if (!error.isNetworkError) throw error;
      this.onMessage('You are offline. Using the last saved catalogue.');
    }
    return result;
  }

  async logout({ notify = true } = {}) {
    this.session = null;
    if (this.db) {
      await transaction(this.db, ['auth'], 'readwrite', tx => {
        tx.objectStore('auth').delete(AUTH_KEY);
      });
    }
    this.emitState();
    if (notify) this.onMessage('Signed out.');
  }

  async cachedCatalogue() {
    if (!this.db) return null;
    const entry = await transaction(this.db, ['catalogue'], 'readonly', tx =>
      requestResult(tx.objectStore('catalogue').get(CATALOGUE_KEY)));
    return entry?.products || null;
  }

  async refreshCatalogue() {
    if (!this.session || !navigator.onLine) return this.cachedCatalogue();
    const result = await this.authRequest('/catalogue');
    await transaction(this.db, ['catalogue'], 'readwrite', tx => {
      tx.objectStore('catalogue').put({ key: CATALOGUE_KEY, products: result.products || [], saved_at: Date.now() });
    });
    this.emitState();
    return result.products || [];
  }

  async getCatalogue() {
    return (await this.cachedCatalogue()) || [];
  }

  async getOutbox() {
    if (!this.db) return [];
    const rows = await transaction(this.db, ['outbox'], 'readonly', tx =>
      requestResult(tx.objectStore('outbox').getAll()));
    return rows.sort((a, b) => a.created_at - b.created_at);
  }

  async queue(operation) {
    if (!this.db) throw new Error('Local storage is not ready');
    const item = {
      ...operation,
      client_uuid: operation.client_uuid || makeUuid(),
      created_at: Date.now(),
      attempts: 0,
      next_attempt_at: 0,
    };
    await transaction(this.db, ['outbox'], 'readwrite', tx => {
      tx.objectStore('outbox').put(item);
    });
    this.emitState();
    this.flush();
    return item;
  }

  async queueCount() {
    if (!this.db) return 0;
    return transaction(this.db, ['outbox'], 'readonly', tx =>
      requestResult(tx.objectStore('outbox').count()));
  }

  async updateQueued(item) {
    await transaction(this.db, ['outbox'], 'readwrite', tx => {
      tx.objectStore('outbox').put(item);
    });
  }

  async removeQueued(clientUuid) {
    await transaction(this.db, ['outbox'], 'readwrite', tx => {
      tx.objectStore('outbox').delete(clientUuid);
    });
  }

  async emitState() {
    this.onState({
      online: navigator.onLine,
      queued: await this.queueCount(),
      staff: this.session?.staff || null,
    });
  }

  async flush() {
    if (this.flushing || !this.session || !navigator.onLine) {
      this.emitState();
      return { sent: 0, skipped: true };
    }

    const now = Date.now();
    const queued = (await this.getOutbox())
      .filter(item => (item.next_attempt_at || 0) <= now)
      .slice(0, 200);
    if (!queued.length) {
      this.emitState();
      return { sent: 0 };
    }

    this.flushing = true;
    try {
      let response;
      try {
        response = await this.authRequest('/sync', {
          method: 'POST',
          body: JSON.stringify({ operations: queued }),
        });
      } catch (error) {
        if (error instanceof AuthExpiredError) throw error;
        for (const item of queued) {
          item.attempts = (item.attempts || 0) + 1;
          item.next_attempt_at = Date.now() + backoffMs(item.attempts);
          await this.updateQueued(item);
        }
        if (!error.isNetworkError) this.onMessage(error.message);
        return { sent: 0, retrying: queued.length };
      }

      const results = new Map((response.results || []).map(result => [result.client_uuid, result]));
      let sent = 0;
      for (const item of queued) {
        const result = results.get(item.client_uuid);
        if (!result) {
          item.attempts = (item.attempts || 0) + 1;
          item.next_attempt_at = Date.now() + backoffMs(item.attempts);
          await this.updateQueued(item);
        } else if (result.ok) {
          await this.removeQueued(item.client_uuid);
          sent += 1;
        } else if (result.retryable) {
          item.attempts = (item.attempts || 0) + 1;
          item.next_attempt_at = Date.now() + backoffMs(item.attempts);
          await this.updateQueued(item);
        } else {
          await this.removeQueued(item.client_uuid);
          this.onMessage(result.error || 'The server rejected one queued change.');
        }
      }

      // A successful HTTP response is enough to re-read the server catalogue;
      // the per-operation result above remains the authority for queue removal.
      try {
        await this.refreshCatalogue();
      } catch (error) {
        if (!(error instanceof AuthExpiredError)) this.onMessage('Saved changes reached the server, but stock refresh is waiting.');
      }
      this.emitState();
      return { sent, rejected: queued.length - sent };
    } finally {
      this.flushing = false;
      this.emitState();
    }
  }

  async hasOpenShift() {
    try {
      const result = await this.authRequest('/shifts/current');
      return !!result.open;
    } catch {
      return false; // offline or unreachable: don't block login on this check
    }
  }

  async openShift(openingFloat) {
    try {
      return await this.authRequest('/shifts/open', {
        method: 'POST',
        body: JSON.stringify({ opening_float: Number(openingFloat) || 0 }),
      });
    } catch (error) {
      if (error.status === 409) return { alreadyOpen: true };
      throw error;
    }
  }

  async closeShift(countedCash, note = '') {
    return this.authRequest('/shifts/close', {
      method: 'POST',
      body: JSON.stringify({ counted_cash: Number(countedCash), note }),
    });
  }

  async dashboard() {
    return this.authRequest('/dashboard');
  }

  async daySummary(date) {
    // The owner's day card only. An attendant session must never even ask.
    if (this.session?.staff?.role !== 'owner') throw new Error('Only the owner can do that');
    if (!navigator.onLine) {
      const error = new Error('You are offline. The day summary needs a connection.');
      error.isNetworkError = true;
      throw error;
    }
    const query = date ? `?date=${encodeURIComponent(date)}` : '';
    return this.authRequest(`/day/summary${query}`);   // 401 -> logout + AuthExpiredError, as elsewhere
  }

  // Owner-only shop settings (report email, float, hours, trading days).
  async shopSettings() {
    this.requireOwnerOnline();
    return this.authRequest('/shop/settings');
  }

  async saveShopSettings(settings) {
    this.requireOwnerOnline();
    return this.authRequest('/shop/settings', { method: 'PUT', body: JSON.stringify(settings) });
  }

  // Cash leaving the till (bank drop, supplier, bill, other). Queued like a sale, so
  // it works offline and replays safely. Both roles can record one; only the owner
  // can read the list. Refunds are not recorded here: they come from voiding a sale.
  async recordCashOut({ amount, reason, note }) {
    return this.queue({
      type: 'cash_out',
      amount: Number(amount),
      reason,
      note: note || null,
      occurred_at: new Date().toISOString(),
    });
  }

  // The evening count of the till, by whoever closes the day. Queued like a sale, so it
  // works offline and replays safely. The server tells the phone nothing back except
  // "recorded": expected cash and variance are for the owner only.
  async recordDayCount(countedCash) {
    return this.queue({
      type: 'day_count',
      counted_cash: Number(countedCash),
      occurred_at: new Date().toISOString(),
    });
  }

  // Owner-only, online-only: one report period. granularity is 'day' | 'week' | 'month';
  // date is any YYYY-MM-DD inside the period (default today, in the shop's timezone).
  async reports(granularity, date) {
    this.requireOwnerOnline('Reports need a connection');
    const q = `?granularity=${encodeURIComponent(granularity)}${date ? `&date=${encodeURIComponent(date)}` : ''}`;
    return this.authRequest(`/reports${q}`);
  }

  // Owner only, online only: send the M-Pesa code for the KES 100 day pass. Once the operator approves it,
  // every quarter, half-year and year report is open until midnight (shop time) that day.
  async requestReport(mpesaCode) {
    this.requireOwnerOnline('Sending the payment code needs a connection');
    return this.authRequest('/reports/purchase', { method: 'POST', body: JSON.stringify({ mpesa_code: mpesaCode }) });
  }

  // Owner only, online only: enter or correct the count for a day (default: today).
  async ownerCountDay(date, countedCash) {
    this.requireOwnerOnline('Saving the count needs a connection');
    return this.authRequest('/day/count', {
      method: 'POST',
      body: JSON.stringify({ date: date || null, counted_cash: countedCash }),
    });
  }

  // Void a sale (owner only, online only, never queued). refundCash is the cash
  // handed back from the till, or null when nothing was refunded.
  async voidSale(saleId, { reason, refundCash = null }) {
    this.requireOwnerOnline('Voiding a sale needs a connection');
    return this.authRequest(`/sales/${encodeURIComponent(saleId)}/void`, {
      method: 'POST',
      body: JSON.stringify({ reason, refund_cash: refundCash }),
    });
  }

  async daySales(date) {
    this.requireOwnerOnline('The day sales list needs a connection');
    return this.authRequest(`/day/sales${date ? `?date=${encodeURIComponent(date)}` : ''}`);
  }

  async dayCashOuts(date) {
    this.requireOwnerOnline('The cash-out list needs a connection');
    return this.authRequest(`/day/cash-out${date ? `?date=${encodeURIComponent(date)}` : ''}`);
  }

  // Logo: any signed-in role may read it (branding); only the owner may change it, online only.
  // shopLogo() gives { has_logo, content_type, data_uri } ready to drop into an <img>.
  async shopLogo() {
    return this.authRequest('/shop/logo');
  }

  async saveShopLogo({ content_type, data_base64 }) {
    this.requireOwnerOnline('Saving the logo needs a connection');
    return this.authRequest('/shop/logo', { method: 'PUT', body: JSON.stringify({ content_type, data_base64 }) });
  }

  async removeShopLogo() {
    this.requireOwnerOnline('Removing the logo needs a connection');
    return this.authRequest('/shop/logo', { method: 'DELETE' });
  }

  requireOwnerOnline(needs = 'Settings need a connection') {
    if (this.session?.staff?.role !== 'owner') throw new Error('Only the owner can do that');
    if (!navigator.onLine) {
      const error = new Error(`You are offline. ${needs}.`);
      error.isNetworkError = true;
      throw error;
    }
  }

  async changeOwnPin(currentPin, newPin) {
    return this.authRequest('/auth/change-pin', {
      method: 'POST',
      body: JSON.stringify({ current_pin: String(currentPin), new_pin: String(newPin) }),
    });
  }

  async updateOwnProfile({ name, phone, currentPin }) {
    const result = await this.authRequest('/auth/update-profile', {
      method: 'POST',
      body: JSON.stringify({ name, phone, current_pin: String(currentPin) }),
    });
    if (this.session) {
      this.session = { ...this.session, staff: { ...this.session.staff, name: result.name, phone: result.phone } };
      await transaction(this.db, ['auth'], 'readwrite', tx => {
        tx.objectStore('auth').put({ key: AUTH_KEY, ...this.session });
      });
      this.emitState();
    }
    return result;
  }

  async listStaff() {
    const result = await this.authRequest('/staff');
    return result.staff || [];
  }

  async createAttendant({ name, phone, pin }) {
    return this.authRequest('/staff', {
      method: 'POST',
      body: JSON.stringify({ name, phone, pin }),
    });
  }

  async resetStaffPin(staffId, pin) {
    return this.authRequest(`/staff/${staffId}/reset-pin`, {
      method: 'POST',
      body: JSON.stringify({ pin: String(pin) }),
    });
  }

  async setStaffActive(staffId, active) {
    return this.authRequest(`/staff/${staffId}/active`, {
      method: 'PATCH',
      body: JSON.stringify({ active: !!active }),
    });
  }

  async updateStaff(staffId, { name, phone }) {
    return this.authRequest(`/staff/${staffId}`, {
      method: 'PATCH',
      body: JSON.stringify({ name, phone }),
    });
  }

  async deleteStaff(staffId) {
    return this.authRequest(`/staff/${staffId}`, { method: 'DELETE' });
  }

  async addProduct(product) {
    return this.authRequest('/products', {
      method: 'POST',
      body: JSON.stringify(product),
    });
  }

  async listProducts() {
    const result = await this.authRequest('/products');
    return result.products || [];
  }

  async setProductActive(productId, active) {
    return this.authRequest(`/products/${productId}/active`, {
      method: 'PATCH',
      body: JSON.stringify({ active: !!active }),
    });
  }

  async setProductPrice(productId, sellPrice) {
    return this.authRequest(`/products/${productId}/price`, {
      method: 'PATCH',
      body: JSON.stringify({ sell_price: Number(sellPrice) }),
    });
  }

  async listPendingWriteoffs() {
    const result = await this.authRequest('/writeoffs/pending');
    return result.requests || [];
  }

  async decideWriteoff(requestId, approve, note) {
    return this.authRequest(`/writeoffs/${requestId}/decide`, {
      method: 'POST',
      body: JSON.stringify({ approve: !!approve, note: note || undefined }),
    });
  }

  async createBill({ name, amount, due_date }) {
    return this.authRequest('/bills', {
      method: 'POST',
      body: JSON.stringify({ name, amount, due_date }),
    });
  }

  // amount is optional: the real figure for a bill generated as an estimate (WiFi, KPLC).
  async markBillPaid(billId, amount) {
    return this.authRequest(`/bills/${billId}/paid`, amount == null
      ? { method: 'POST' }
      : { method: 'POST', body: JSON.stringify({ amount }) });
  }

  async createBillTemplate({ name, amount, amount_varies, due_day, every_n_months, start_month }) {
    return this.authRequest('/bill-templates', {
      method: 'POST',
      body: JSON.stringify({ name, amount, amount_varies, due_day, every_n_months, start_month }),
    });
  }

  async updateBillTemplate(templateId, { name, amount, amount_varies, due_day }) {
    return this.authRequest(`/bill-templates/${templateId}`, {
      method: 'PATCH',
      body: JSON.stringify({ name, amount, amount_varies, due_day }),
    });
  }

  async endBillTemplate(templateId) {
    return this.authRequest(`/bill-templates/${templateId}/end`, { method: 'POST' });
  }
}

// Bills worth planning for: unpaid and due within `days` days of `today` (both 'YYYY-MM-DD'),
// overdue ones included, most urgent first. Each gets daysLeft (negative = overdue). Pure, so
// the UAT smoke test can check it with fixed dates.
function billsDueSoon(bills, today, days = 5) {
  const dayNumber = iso => Date.UTC(+iso.slice(0, 4), +iso.slice(5, 7) - 1, +iso.slice(8, 10)) / 86400000;
  const start = dayNumber(today);
  return (bills || [])
    .filter(bill => !bill.paid_at)
    .map(bill => ({ ...bill, daysLeft: dayNumber(String(bill.due_date)) - start }))
    .filter(bill => bill.daysLeft <= days)
    .sort((a, b) => a.daysLeft - b.daysLeft);
}

export { AuthExpiredError, makeUuid, billsDueSoon };
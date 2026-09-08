-- ============================================================================
-- GentsThriftKe — shop backend, schema
-- PostgreSQL 14+
--
-- Design rules this schema enforces, and why:
--
--  1. STOCK IS A LEDGER, NOT A NUMBER.  There is no products.qty column that
--     anyone can edit.  Every piece that enters or leaves the shop is a row in
--     stock_movement.  On-hand is a SUM.  An attendant cannot make 3 trousers
--     disappear by typing over a cell -- the only way to reduce stock is to
--     record a sale, a return, or a write-off, and each of those names a person.
--
--  2. SALES ARE IMMUTABLE.  A mistake is corrected by voiding (owner only),
--     which writes reversing stock movements.  Nothing is ever UPDATEd or
--     DELETEd out of existence, so the history can be trusted in a dispute.
--
--  3. COST IS SNAPSHOTTED AT SALE TIME.  sale_line.unit_cost is written from
--     the weighted-average cost at that moment.  Restocking later at a higher
--     price does not retroactively rewrite last month's profit.
--
--  4. MONEY OWED IS PER SALE, NEVER PER LINE.  balance = total - payments,
--     computed in v_sale_totals.  The Excel workbook computed it per line
--     against the whole order total and reported KES 7,800 of debt that did
--     not exist.
--
--  5. THE ATTENDANT CANNOT SEE COST OR MARGIN.  Enforced with column-level
--     GRANTs and RLS in 03_security.sql, not by hiding buttons in the UI.
-- ============================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- gen_random_uuid(), crypt()

-- ---------------------------------------------------------------- reference

CREATE TYPE staff_role     AS ENUM ('owner','attendant');
CREATE TYPE movement_reason AS ENUM
  ('delivery','sale','sale_void','return','write_off','count_adjust','opening_balance');
CREATE TYPE pay_method     AS ENUM ('mpesa','cash','bank');
CREATE TYPE sale_status    AS ENUM ('complete','void');

-- ---------------------------------------------------------------- people

CREATE TABLE staff (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name        text        NOT NULL,
  phone       text        NOT NULL UNIQUE,
  role        staff_role  NOT NULL DEFAULT 'attendant',
  pin_hash    text        NOT NULL,          -- bcrypt of a 4-6 digit PIN
  active      boolean     NOT NULL DEFAULT true,
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT staff_phone_fmt CHECK (phone ~ '^\+?[0-9]{9,15}$')
);
COMMENT ON COLUMN staff.pin_hash IS
  'A shop phone is shared and grubby; a 5-digit PIN is what actually gets used. '
  'Rate limiting lives in the API, not here.';

-- ---------------------------------------------------------------- catalogue

CREATE TABLE product (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sku           text UNIQUE,
  name          text        NOT NULL,
  category      text        NOT NULL DEFAULT 'Other',
  sell_price    numeric(10,2) NOT NULL CHECK (sell_price >= 0),
  reorder_level integer     NOT NULL DEFAULT 2 CHECK (reorder_level >= 0),
  active        boolean     NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT product_name_clean CHECK (name = btrim(name) AND length(name) > 0)
);
-- The workbook had 'Cardigans ' with a trailing space, which SUMIF treated as a
-- different product from 'Cardigans'. btrim in the constraint kills that class of bug.
CREATE UNIQUE INDEX product_name_uniq ON product (lower(name)) WHERE active;

CREATE TABLE price_change (
  id          bigserial PRIMARY KEY,
  product_id  uuid NOT NULL REFERENCES product(id),
  old_price   numeric(10,2),
  new_price   numeric(10,2) NOT NULL,
  changed_by  uuid NOT NULL REFERENCES staff(id),
  changed_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON price_change (product_id, changed_at DESC);

-- ---------------------------------------------------------------- shifts
-- An attendant opens a shift with a counted float and closes it with counted
-- cash.  The system knows what cash *should* be there.  The variance column is
-- the single most useful number in this whole schema once staff are involved.

CREATE TABLE shift (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  staff_id       uuid NOT NULL REFERENCES staff(id),
  opened_at      timestamptz NOT NULL DEFAULT now(),
  opening_float  numeric(10,2) NOT NULL DEFAULT 0 CHECK (opening_float >= 0),
  closed_at      timestamptz,
  counted_cash   numeric(10,2) CHECK (counted_cash >= 0),
  close_note     text,
  CONSTRAINT shift_close_complete
    CHECK ( (closed_at IS NULL AND counted_cash IS NULL)
         OR (closed_at IS NOT NULL AND counted_cash IS NOT NULL) ),
  CONSTRAINT shift_closes_after_open CHECK (closed_at IS NULL OR closed_at >= opened_at)
);
-- One open shift per person at a time.
CREATE UNIQUE INDEX shift_one_open_per_staff ON shift (staff_id) WHERE closed_at IS NULL;
CREATE INDEX ON shift (opened_at DESC);

-- ---------------------------------------------------------------- sales

CREATE TABLE sale (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_uuid    uuid NOT NULL UNIQUE,   -- generated on the phone; makes sync idempotent
  staff_id       uuid NOT NULL REFERENCES staff(id),
  shift_id       uuid REFERENCES shift(id),
  customer_name  text,
  customer_phone text,
  occurred_at    timestamptz NOT NULL DEFAULT now(),
  status         sale_status NOT NULL DEFAULT 'complete',
  note           text,
  voided_by      uuid REFERENCES staff(id),
  voided_at      timestamptz,
  void_reason    text,
  created_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sale_void_complete
    CHECK ( (status = 'complete' AND voided_by IS NULL AND voided_at IS NULL)
         OR (status = 'void' AND voided_by IS NOT NULL AND voided_at IS NOT NULL
             AND void_reason IS NOT NULL) )
);
COMMENT ON COLUMN sale.client_uuid IS
  'The phone mints this before the sale leaves the device. Replaying a queued '
  'sync batch on a flaky Safaricom connection can therefore never double-post a sale.';
CREATE INDEX ON sale (occurred_at DESC);
CREATE INDEX ON sale (staff_id, occurred_at DESC);
CREATE INDEX ON sale (shift_id) WHERE shift_id IS NOT NULL;

CREATE TABLE sale_line (
  id          bigserial PRIMARY KEY,
  sale_id     uuid NOT NULL REFERENCES sale(id) ON DELETE RESTRICT,
  product_id  uuid NOT NULL REFERENCES product(id),
  qty         integer NOT NULL CHECK (qty > 0),
  unit_price  numeric(10,2) NOT NULL CHECK (unit_price >= 0),
  unit_cost   numeric(10,2) NOT NULL CHECK (unit_cost >= 0),  -- snapshot, see rule 3
  UNIQUE (sale_id, product_id)
);
CREATE INDEX ON sale_line (product_id);

CREATE TABLE payment (
  id          bigserial PRIMARY KEY,
  sale_id     uuid NOT NULL REFERENCES sale(id) ON DELETE RESTRICT,
  client_uuid uuid NOT NULL UNIQUE,
  method      pay_method NOT NULL,
  amount      numeric(10,2) NOT NULL CHECK (amount > 0),
  received_at timestamptz NOT NULL DEFAULT now(),
  staff_id    uuid NOT NULL REFERENCES staff(id),
  shift_id    uuid REFERENCES shift(id),
  mpesa_ref   text
);
-- Separate rows means a customer who clears a debt three weeks later is recorded
-- as a payment on that day, not by editing the original sale.
CREATE INDEX ON payment (sale_id);
CREATE INDEX ON payment (received_at DESC);

-- ---------------------------------------------------------------- stock ledger

CREATE TABLE stock_movement (
  id           bigserial PRIMARY KEY,
  client_uuid  uuid UNIQUE,               -- null for server-generated rows
  product_id   uuid NOT NULL REFERENCES product(id),
  qty_delta    integer NOT NULL CHECK (qty_delta <> 0),   -- +in, -out
  unit_cost    numeric(10,2) CHECK (unit_cost >= 0),      -- required on inbound
  reason       movement_reason NOT NULL,
  sale_id      uuid REFERENCES sale(id),
  staff_id     uuid NOT NULL REFERENCES staff(id),
  occurred_at  timestamptz NOT NULL DEFAULT now(),
  note         text,
  CONSTRAINT inbound_needs_cost
    CHECK ( (qty_delta > 0 AND unit_cost IS NOT NULL) OR qty_delta < 0 ),
  CONSTRAINT sale_movements_are_outbound
    CHECK ( reason <> 'sale' OR qty_delta < 0 ),
  CONSTRAINT sale_movements_reference_a_sale
    CHECK ( reason NOT IN ('sale','sale_void') OR sale_id IS NOT NULL )
);
CREATE INDEX ON stock_movement (product_id, occurred_at);
CREATE INDEX ON stock_movement (occurred_at DESC);
CREATE INDEX ON stock_movement (reason) WHERE reason IN ('write_off','count_adjust');

-- ---------------------------------------------------------------- bills

CREATE TABLE bill (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  period      date NOT NULL,             -- always the 1st: 2026-09-01
  name        text NOT NULL,
  amount      numeric(10,2) NOT NULL CHECK (amount >= 0),
  due_date    date NOT NULL,
  paid_at     timestamptz,
  paid_by     uuid REFERENCES staff(id),
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT bill_period_is_month_start CHECK (period = date_trunc('month', period)::date),
  CONSTRAINT bill_paid_complete CHECK ((paid_at IS NULL) = (paid_by IS NULL))
);
-- period is a real DATE, not the text 'Aug-26'.  In the workbook some rows held
-- text and some held dates, so SUMIFS silently returned 0 and KES 57,100 of
-- September bills never appeared in any total.  A typed column makes that
-- impossible rather than merely unlikely.
CREATE INDEX ON bill (period);
CREATE UNIQUE INDEX bill_no_dupes ON bill (period, lower(name));

-- ---------------------------------------------------------------- audit

CREATE TABLE audit_log (
  id         bigserial PRIMARY KEY,
  table_name text NOT NULL,
  row_id     text NOT NULL,
  action     text NOT NULL,
  actor      uuid,
  before     jsonb,
  after      jsonb,
  at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON audit_log (table_name, row_id);
CREATE INDEX ON audit_log (at DESC);
CREATE INDEX ON audit_log (actor, at DESC);

COMMIT;

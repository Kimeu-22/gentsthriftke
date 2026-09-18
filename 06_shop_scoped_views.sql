-- ============================================================================
-- GentsThriftKe — shop-scoped views and procedures
--
-- Every view and sp_* function here is owned by the database owner, and a
-- table's owner bypasses that table's row-level security by default — so
-- RLS from 05_multi_tenant.sql does NOT, by itself, stop these views or
-- functions from mixing shops together. Each one gets an explicit shop_id
-- filter to make that impossible regardless of ownership/RLS quirks.
--
-- Every statement here is CREATE OR REPLACE, so this file is safe to re-run.
-- ============================================================================

BEGIN;

-- ---------------------------------------------------------------- stock views

CREATE OR REPLACE VIEW v_stock_on_hand AS
SELECT p.id                AS product_id,
       p.name,
       p.category,
       p.sell_price,
       p.reorder_level,
       p.active,
       COALESCE(m.on_hand, 0)                        AS on_hand,
       COALESCE(m.received, 0)                       AS total_received,
       COALESCE(s.sold, 0)                           AS total_sold,
       fn_avg_cost(p.id)                             AS avg_cost,
       (COALESCE(m.on_hand,0) * fn_avg_cost(p.id))::numeric(12,2) AS stock_value_cost,
       (COALESCE(m.on_hand,0) * p.sell_price)::numeric(12,2)      AS stock_value_retail,
       m.first_stocked,
       CASE WHEN COALESCE(m.on_hand,0) <= 0                    THEN 'finished'
            WHEN COALESCE(m.on_hand,0) <= p.reorder_level      THEN 'low'
            ELSE 'ok' END                            AS stock_status
FROM product p
LEFT JOIN (
  SELECT product_id,
         SUM(qty_delta)                                        AS on_hand,
         SUM(qty_delta) FILTER (WHERE qty_delta > 0 AND reason <> 'sale_void') AS received,
         MIN(occurred_at) FILTER (WHERE qty_delta > 0)          AS first_stocked
  FROM stock_movement WHERE shop_id = current_shop() GROUP BY product_id
) m ON m.product_id = p.id
LEFT JOIN (
  SELECT sl.product_id, SUM(sl.qty) AS sold
  FROM sale_line sl JOIN sale s ON s.id = sl.sale_id
  WHERE s.status = 'complete' AND s.shop_id = current_shop()
  GROUP BY sl.product_id
) s ON s.product_id = p.id
WHERE p.shop_id = current_shop();

CREATE OR REPLACE VIEW v_product_velocity AS
SELECT v.*,
       GREATEST(1, EXTRACT(day FROM now() - v.first_stocked)::int) AS days_stocked,
       ROUND(v.total_sold::numeric
             / NULLIF(GREATEST(1, EXTRACT(day FROM now() - v.first_stocked)::int),0), 3)
                                                                   AS units_per_day,
       CASE WHEN v.total_sold = 0 THEN NULL
            ELSE CEIL(v.on_hand::numeric
                 / (v.total_sold::numeric
                    / GREATEST(1, EXTRACT(day FROM now() - v.first_stocked)::int)))::int
       END                                                         AS days_of_cover,
       ROUND(100.0 * v.total_sold / NULLIF(v.total_received,0), 1) AS sell_through_pct
FROM v_stock_on_hand v
WHERE v.first_stocked IS NOT NULL AND v.active;

CREATE OR REPLACE VIEW v_catalogue_public AS
SELECT product_id, name, category, sell_price, on_hand, stock_status
FROM v_stock_on_hand WHERE active;

-- ---------------------------------------------------------------- sale money

CREATE OR REPLACE VIEW v_sale_totals AS
SELECT s.id AS sale_id,
       s.occurred_at,
       s.staff_id,
       s.shift_id,
       s.customer_name,
       s.customer_phone,
       s.status,
       COALESCE(l.total, 0)                       AS total,
       COALESCE(l.cost, 0)                        AS cost_of_goods,
       COALESCE(l.total, 0) - COALESCE(l.cost, 0) AS gross_profit,
       COALESCE(p.paid, 0)                        AS paid,
       GREATEST(COALESCE(l.total,0) - COALESCE(p.paid,0), 0) AS balance
FROM sale s
LEFT JOIN (SELECT sale_id, SUM(qty*unit_price) AS total, SUM(qty*unit_cost) AS cost
           FROM sale_line GROUP BY sale_id) l ON l.sale_id = s.id
LEFT JOIN (SELECT sale_id, SUM(amount) AS paid
           FROM payment GROUP BY sale_id) p ON p.sale_id = s.id
WHERE s.shop_id = current_shop();

CREATE OR REPLACE VIEW v_debtors AS
SELECT sale_id, customer_name, customer_phone, occurred_at, total, paid, balance,
       (CURRENT_DATE - occurred_at::date) AS days_outstanding
FROM v_sale_totals
WHERE status = 'complete' AND balance > 0
ORDER BY occurred_at;

-- ---------------------------------------------------------------- month P&L

CREATE OR REPLACE VIEW v_month_pnl AS
WITH months AS (
  SELECT date_trunc('month', occurred_at)::date AS period FROM sale WHERE shop_id = current_shop()
  UNION SELECT period FROM bill WHERE shop_id = current_shop()
  UNION SELECT date_trunc('month', occurred_at)::date FROM stock_movement WHERE shop_id = current_shop()
  UNION SELECT date_trunc('month', received_at)::date FROM payment WHERE shop_id = current_shop()
),
s AS (
  SELECT date_trunc('month', occurred_at)::date AS period,
         SUM(total) AS sales, SUM(cost_of_goods) AS cogs, SUM(gross_profit) AS profit,
         COUNT(*) AS orders
  FROM v_sale_totals WHERE status='complete'
  GROUP BY 1
),
-- Cash collected is tracked by when the money actually arrived (payment.received_at),
-- not by the month of the original sale - a debt paid off next month belongs to
-- next month's collected figure, not the month it was sold. Payments on voided
-- sales are excluded so a void removes the sale AND its money from the month.
c AS (
  SELECT date_trunc('month', p.received_at)::date AS period,
         SUM(p.amount) AS collected
  FROM payment p
  JOIN sale sl ON sl.id = p.sale_id AND sl.status = 'complete'
  WHERE p.shop_id = current_shop()
  GROUP BY 1
),
b AS (
  SELECT period, SUM(amount) AS bills,
         SUM(amount) FILTER (WHERE paid_at IS NULL) AS bills_unpaid
  FROM bill WHERE shop_id = current_shop() GROUP BY 1
),
k AS (
  SELECT date_trunc('month', occurred_at)::date AS period,
         SUM(qty_delta * unit_cost) AS stock_spend
  FROM stock_movement WHERE reason = 'delivery' AND shop_id = current_shop() GROUP BY 1
)
SELECT m.period,
       COALESCE(s.sales,0)      AS sales,
       COALESCE(s.cogs,0)       AS cost_of_goods,
       COALESCE(s.profit,0)     AS gross_profit,
       COALESCE(c.collected,0)  AS cash_collected,
       COALESCE(s.orders,0)     AS orders,
       COALESCE(b.bills,0)      AS bills,
       COALESCE(b.bills_unpaid,0) AS bills_unpaid,
       COALESCE(k.stock_spend,0)  AS stock_spend,
       COALESCE(s.profit,0) - COALESCE(b.bills,0) AS net_after_bills
FROM months m
LEFT JOIN s USING (period) LEFT JOIN c USING (period)
LEFT JOIN b USING (period) LEFT JOIN k USING (period)
ORDER BY m.period DESC;

-- ---------------------------------------------------------------- shifts

CREATE OR REPLACE VIEW v_shift_reconciliation AS
SELECT sh.id AS shift_id, sh.staff_id, st.name AS staff_name,
       sh.opened_at, sh.closed_at, sh.opening_float,
       COALESCE(c.cash_in, 0)                          AS cash_taken,
       sh.opening_float + COALESCE(c.cash_in, 0)       AS expected_cash,
       sh.counted_cash,
       sh.counted_cash - (sh.opening_float + COALESCE(c.cash_in,0)) AS variance,
       COALESCE(t.non_cash, 0)                         AS mpesa_and_bank,
       COALESCE(so.sales_total, 0)                     AS sales_total,
       COALESCE(so.order_count, 0)                     AS orders,
       sh.close_note
FROM shift sh
JOIN staff st ON st.id = sh.staff_id
LEFT JOIN (SELECT p.shift_id, SUM(p.amount) AS cash_in
           FROM payment p JOIN sale sl ON sl.id = p.sale_id AND sl.status = 'complete'
           WHERE p.method='cash' GROUP BY p.shift_id) c ON c.shift_id = sh.id
LEFT JOIN (SELECT p.shift_id, SUM(p.amount) AS non_cash
           FROM payment p JOIN sale sl ON sl.id = p.sale_id AND sl.status = 'complete'
           WHERE p.method <> 'cash' GROUP BY p.shift_id) t ON t.shift_id = sh.id
LEFT JOIN (SELECT shift_id, SUM(total) AS sales_total, COUNT(*) AS order_count
           FROM v_sale_totals WHERE status = 'complete' AND shift_id IS NOT NULL
           GROUP BY shift_id) so ON so.shift_id = sh.id
WHERE sh.shop_id = current_shop();

CREATE OR REPLACE VIEW v_shrinkage AS
SELECT p.name, m.occurred_at, m.qty_delta, m.reason, st.name AS recorded_by,
       (ABS(m.qty_delta) * fn_avg_cost(m.product_id))::numeric(12,2) AS cost_value,
       m.note
FROM stock_movement m
JOIN product p ON p.id = m.product_id
JOIN staff st ON st.id = m.staff_id
WHERE m.reason IN ('write_off','count_adjust') AND m.qty_delta < 0
  AND m.shop_id = current_shop()
ORDER BY m.occurred_at DESC;

-- ============================================================================
-- Stored procedures. These run SECURITY DEFINER (as the database owner), so
-- they bypass RLS on every table they touch — the shop check has to be
-- written into the function body explicitly.
-- ============================================================================

CREATE OR REPLACE FUNCTION sp_record_sale(
  p_client_uuid uuid,
  p_staff       uuid,
  p_lines       jsonb,
  p_payments    jsonb,
  p_customer    text    DEFAULT NULL,
  p_phone       text    DEFAULT NULL,
  p_occurred_at timestamptz DEFAULT now(),
  p_note        text    DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_sale     uuid;
  v_shift    uuid;
  v_shop     uuid;
  v_line     jsonb;
  v_pay      jsonb;
  v_pid      uuid;
  v_qty      integer;
  v_onhand   integer;
  v_cost     numeric(10,2);
  v_name     text;
BEGIN
  SELECT id INTO v_sale FROM sale WHERE client_uuid = p_client_uuid;
  IF FOUND THEN RETURN v_sale; END IF;

  IF jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'A sale needs at least one item' USING ERRCODE = '23514';
  END IF;

  SELECT shop_id INTO v_shop FROM staff WHERE id = p_staff;
  IF v_shop IS NULL THEN
    RAISE EXCEPTION 'Unknown staff member' USING ERRCODE = '23503';
  END IF;

  SELECT id INTO v_shift FROM shift WHERE staff_id = p_staff AND closed_at IS NULL;

  INSERT INTO sale (client_uuid, staff_id, shop_id, shift_id, customer_name, customer_phone,
                    occurred_at, note)
  VALUES (p_client_uuid, p_staff, v_shop, v_shift, NULLIF(btrim(p_customer),''),
          NULLIF(btrim(p_phone),''), p_occurred_at, NULLIF(btrim(p_note),''))
  RETURNING id INTO v_sale;

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    v_pid := (v_line->>'product_id')::uuid;
    v_qty := (v_line->>'qty')::int;

    -- Lock the product row so two phones selling the last shacket at the same
    -- moment serialise instead of both succeeding. Scoped to this staff
    -- member's own shop: a sale can never reference another shop's product.
    SELECT name INTO v_name FROM product WHERE id = v_pid AND shop_id = v_shop FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Unknown product %', v_pid USING ERRCODE = '23503';
    END IF;

    v_onhand := fn_on_hand(v_pid);
    IF v_onhand < v_qty THEN
      RAISE EXCEPTION 'Only % of % left in stock, tried to sell %',
        v_onhand, v_name, v_qty USING ERRCODE = 'P0001';
    END IF;

    v_cost := fn_avg_cost(v_pid, p_occurred_at);

    INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
    VALUES (v_sale, v_pid, v_qty, (v_line->>'unit_price')::numeric, v_cost);

    INSERT INTO stock_movement (product_id, qty_delta, reason, sale_id, staff_id, shop_id, occurred_at)
    VALUES (v_pid, -v_qty, 'sale', v_sale, p_staff, v_shop, p_occurred_at);
  END LOOP;

  FOR v_pay IN SELECT * FROM jsonb_array_elements(COALESCE(p_payments,'[]'::jsonb)) LOOP
    INSERT INTO payment (sale_id, client_uuid, method, amount, staff_id, shop_id, shift_id,
                         received_at, mpesa_ref)
    VALUES (v_sale, (v_pay->>'client_uuid')::uuid, (v_pay->>'method')::pay_method,
            (v_pay->>'amount')::numeric, p_staff, v_shop, v_shift, p_occurred_at,
            NULLIF(v_pay->>'mpesa_ref',''))
    ON CONFLICT (client_uuid) DO NOTHING;
  END LOOP;

  RETURN v_sale;
END;
$$;

CREATE OR REPLACE FUNCTION sp_void_sale(p_sale uuid, p_actor uuid, p_reason text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE r record; v_shop uuid;
BEGIN
  IF COALESCE(btrim(p_reason),'') = '' THEN
    RAISE EXCEPTION 'A void needs a reason' USING ERRCODE = '23514';
  END IF;

  SELECT shop_id INTO v_shop FROM staff WHERE id = p_actor;
  IF v_shop IS NULL OR NOT EXISTS (
       SELECT 1 FROM sale WHERE id = p_sale AND shop_id = v_shop) THEN
    RAISE EXCEPTION 'That sale is not open to voiding' USING ERRCODE = 'P0001';
  END IF;
  IF (SELECT status FROM sale WHERE id = p_sale FOR UPDATE) IS DISTINCT FROM 'complete' THEN
    RAISE EXCEPTION 'That sale is not open to voiding' USING ERRCODE = 'P0001';
  END IF;

  FOR r IN SELECT product_id, qty FROM sale_line WHERE sale_id = p_sale LOOP
    INSERT INTO stock_movement (product_id, qty_delta, unit_cost, reason, sale_id,
                                staff_id, shop_id, note)
    VALUES (r.product_id, r.qty, fn_avg_cost(r.product_id), 'sale_void', p_sale,
            p_actor, v_shop, 'Void: ' || p_reason);
  END LOOP;

  UPDATE sale SET status='void', voided_by=p_actor, voided_at=now(), void_reason=p_reason
  WHERE id = p_sale;
END;
$$;

CREATE OR REPLACE FUNCTION sp_receive_stock(
  p_client_uuid uuid, p_product uuid, p_qty integer, p_unit_cost numeric,
  p_staff uuid, p_occurred_at timestamptz DEFAULT now(), p_note text DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_id bigint; v_shop uuid;
BEGIN
  SELECT id INTO v_id FROM stock_movement WHERE client_uuid = p_client_uuid;
  IF FOUND THEN RETURN v_id; END IF;
  IF p_qty <= 0 THEN
    RAISE EXCEPTION 'Received quantity must be positive' USING ERRCODE='23514';
  END IF;

  SELECT shop_id INTO v_shop FROM staff WHERE id = p_staff;
  IF v_shop IS NULL OR NOT EXISTS (
       SELECT 1 FROM product WHERE id = p_product AND shop_id = v_shop) THEN
    RAISE EXCEPTION 'Unknown product' USING ERRCODE = '23503';
  END IF;

  INSERT INTO stock_movement (client_uuid, product_id, qty_delta, unit_cost,
                              reason, staff_id, shop_id, occurred_at, note)
  VALUES (p_client_uuid, p_product, p_qty, p_unit_cost, 'delivery', p_staff,
          v_shop, p_occurred_at, p_note)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- price_change.shop_id comes from the product being changed, not from a
-- trigger-derived session shop (this trigger is itself SECURITY DEFINER).
CREATE OR REPLACE FUNCTION trg_log_price() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NEW.sell_price IS DISTINCT FROM OLD.sell_price THEN
    INSERT INTO price_change (product_id, shop_id, old_price, new_price, changed_by)
    VALUES (NEW.id, NEW.shop_id, OLD.sell_price, NEW.sell_price,
            COALESCE(NULLIF(current_setting('app.staff_id', true),'')::uuid, NEW.id));
  END IF;
  RETURN NEW;
END;
$$;

COMMIT;

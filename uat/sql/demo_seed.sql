-- ============================================================================
-- GentsThriftKe UAT: demo data
--
-- Two invented shops. No row here comes from a real shop, a real customer or
-- a real payment.
--
--   1. "Demo Mitumba Menswear": six weeks of believable trading, dated
--      relative to TODAY so every rebuild looks current. It has deliveries at
--      changing costs, cash / M-Pesa / credit sales, discounts, voids (one with
--      a refund), write-offs, a price change, closed shifts with a small
--      shortage, day counts, bank drops, bills paid and unpaid, debtors, a
--      waived debt and one report day-pass waiting for the operator. This is
--      the shop for sales demos.
--   2. "Sandbox Practice Shop": a clean shop with a few products and no
--      history, for onboarding and training ("do your first sale here").
--      It also shows that two shops never see each other's data.
--
-- Runs as the database owner (uat/build-db.mjs), after the migrations and the
-- UAT marker. Everything goes through the same stored procedures the app
-- uses (sp_record_sale, sp_receive_stock, sp_void_sale, ...), so the demo
-- data obeys the same rules as real data. Randomness is seeded, so the shape
-- of the data is the same on every rebuild.
--
-- Demo sign-ins (also shown on the UAT sign-in screen through UAT_DEMO_LOGINS):
--   Demo Mitumba Menswear   owner      254700000101  PIN 1234
--                           attendant  254700000102  PIN 5678
--                           attendant  254700000103  PIN 2468
--                           (254700000109 is a deactivated former attendant)
--   Sandbox Practice Shop   owner      254700000201  PIN 1111
--                           attendant  254700000202  PIN 2222
-- ============================================================================

BEGIN;

-- Refuse to run anywhere but a marked UAT database, even if run by hand.
DO $$ BEGIN
  IF to_regclass('gt_uat.environment') IS NULL THEN
    RAISE EXCEPTION 'demo_seed.sql only runs on a UAT database (gt_uat.environment marker missing)';
  END IF;
END $$;

SELECT setseed(0.4242);

-- ------------------------------------------------------------------ shops + staff
INSERT INTO shop (id, name, timezone, default_float, open_time, close_time, trading_days, report_email) VALUES
  ('d0000000-0000-4000-8000-00000000a001', 'Demo Mitumba Menswear', 'Africa/Nairobi', 2000, '09:00', '20:00', '{1,2,3,4,5,6}', 'owner@demo-shop.invalid'),
  ('d0000000-0000-4000-8000-00000000b001', 'Sandbox Practice Shop', 'Africa/Nairobi', 1000, '09:00', '19:00', '{1,2,3,4,5,6}', NULL);

INSERT INTO staff (id, shop_id, name, phone, role, pin_hash, active) VALUES
  ('d0000000-0000-4000-8000-0000000a0101', 'd0000000-0000-4000-8000-00000000a001', 'Wanjiru (Demo Owner)',     '254700000101', 'owner',     crypt('1234', gen_salt('bf')), true),
  ('d0000000-0000-4000-8000-0000000a0102', 'd0000000-0000-4000-8000-00000000a001', 'Otieno (Demo Attendant)',  '254700000102', 'attendant', crypt('5678', gen_salt('bf')), true),
  ('d0000000-0000-4000-8000-0000000a0103', 'd0000000-0000-4000-8000-00000000a001', 'Achieng (Demo Attendant)', '254700000103', 'attendant', crypt('2468', gen_salt('bf')), true),
  ('d0000000-0000-4000-8000-0000000a0109', 'd0000000-0000-4000-8000-00000000a001', 'Kamau (Former Attendant)', '254700000109', 'attendant', crypt('9999', gen_salt('bf')), true),
  ('d0000000-0000-4000-8000-0000000b0201', 'd0000000-0000-4000-8000-00000000b001', 'Sandbox Owner',            '254700000201', 'owner',     crypt('1111', gen_salt('bf')), true),
  ('d0000000-0000-4000-8000-0000000b0202', 'd0000000-0000-4000-8000-00000000b001', 'Sandbox Attendant',        '254700000202', 'attendant', crypt('2222', gen_salt('bf')), true);

-- ------------------------------------------------------------------ demo shop catalogue
-- name, category, sell price, typical unit cost, opening qty, reorder level, popularity weight
CREATE TEMP TABLE demo_catalogue (name text, category text, price numeric, cost numeric, qty int, reorder int, weight int) ON COMMIT DROP;
INSERT INTO demo_catalogue VALUES
  ('Official Trousers (Grey)', 'Official', 950, 550, 30, 8, 9),
  ('Official Trousers (Navy)', 'Official', 950, 550, 22, 8, 7),
  ('Khaki Chinos', 'Casual', 1100, 600, 20, 6, 6),
  ('Official Shirts (White)', 'Shirts', 800, 380, 25, 8, 9),
  ('Official Shirts (Blue Stripe)', 'Shirts', 800, 380, 17, 6, 6),
  ('Floral Shirts', 'Shirts', 850, 400, 12, 4, 4),
  ('Linen Shirts', 'Shirts', 1200, 650,  9, 4, 3),
  ('Polo T-Shirts', 'Casual', 600, 250, 30, 10, 8),
  ('Normal Jeans', 'Casual', 1500, 850, 20, 6, 7),
  ('Non-Fade Black Jeans', 'Casual', 1900, 1000, 10, 4, 5),
  ('Cardigans', 'Knitwear', 1400, 750,  8, 3, 3),
  ('Half-Zip Sweaters', 'Knitwear', 1200, 600,  9, 3, 3),
  ('Crew-Neck Sweaters', 'Knitwear', 1000, 500, 11, 4, 3),
  ('College Jackets', 'Jackets', 2200, 1200,  8, 2, 2),
  ('Shackets', 'Jackets', 1800, 950,  8, 2, 2),
  ('Denim Jackets', 'Jackets', 2000, 1100,  8, 2, 1),
  ('Blazers', 'Official', 2800, 1500,  8, 2, 1),
  ('Flannel Shirts', 'Shirts', 900, 420, 10, 4, 3),
  ('Leather Belts', 'Accessories', 450, 180, 20, 8, 5),
  ('Neckties', 'Accessories', 300, 100, 15, 6, 3),
  ('Socks (3 pairs)', 'Accessories', 300, 120, 40, 12, 8),
  ('Caps', 'Accessories', 500, 200, 10, 4, 2),
  ('Leather Shoes', 'Shoes', 2500, 1400,  8, 3, 2),
  ('Canvas Sneakers', 'Shoes', 1800, 900,  8, 3, 2),
  ('Ankara Shirts', 'Shirts', 1300, 700,  3, 3, 1),   -- starts low: shows up as low stock
  ('Suit Waistcoats', 'Official', 1600, 800,  6, 2, 0);   -- never sells: shows up as a slow mover

INSERT INTO product (shop_id, name, category, sell_price, reorder_level)
SELECT 'd0000000-0000-4000-8000-00000000a001', name, category, price, reorder FROM demo_catalogue;

-- ------------------------------------------------------------------ six weeks of trading
DO $$
DECLARE
  v_shop   constant uuid := 'd0000000-0000-4000-8000-00000000a001';
  v_owner  constant uuid := 'd0000000-0000-4000-8000-0000000a0101';
  v_att1   constant uuid := 'd0000000-0000-4000-8000-0000000a0102';
  v_att2   constant uuid := 'd0000000-0000-4000-8000-0000000a0103';
  v_old    constant uuid := 'd0000000-0000-4000-8000-0000000a0109';
  v_tz     constant text := 'Africa/Nairobi';
  v_days   constant int  := 42;
  v_today  date := (now() AT TIME ZONE 'Africa/Nairobi')::date;
  v_day    date;
  v_staff  uuid;
  v_shift  uuid;
  v_open   timestamptz;
  v_at     timestamptz;
  v_n      int;
  v_lines  jsonb;
  v_total  numeric;
  v_pays   jsonb;
  v_disc   numeric;
  v_sale   uuid;
  v_cash   numeric;
  v_out    numeric;
  v_pick   record;
  v_q      int;
  v_cust   text;
  v_names  text[] := ARRAY['Brian','Kevin','Dennis','Collins','Victor','Ian','Mercy','Faith','Peter','James',
                            'Samuel','Moses','Eric','Allan','Joy','Hassan','Omondi','Mwangi','Kiprop','Walk-in'];
  v_i      int;
  v_ref    int := 100000;
BEGIN
  -- opening stock, 45 days ago, received by the owner
  PERFORM set_config('app.staff_id', v_owner::text, false);
  FOR v_pick IN SELECT p.id, c.qty, c.cost FROM product p JOIN demo_catalogue c ON c.name = p.name WHERE p.shop_id = v_shop LOOP
    PERFORM sp_receive_stock(gen_random_uuid(), v_pick.id, v_pick.qty, v_pick.cost,
                             v_owner, ((v_today - 45)::timestamp + time '08:30') AT TIME ZONE v_tz, 'Opening stock (demo bale)');
  END LOOP;

  -- the former attendant worked the first week, then left
  FOR v_day IN SELECT generate_series(v_today - v_days, v_today, interval '1 day')::date LOOP
    CONTINUE WHEN extract(isodow FROM v_day) = 7;                           -- closed on Sundays

    -- restocks: fast movers come in again every ~two weeks, at a slightly different cost
    IF v_day IN (v_today - 21, v_today - 6) THEN
      PERFORM set_config('app.staff_id', v_owner::text, false);
      FOR v_pick IN SELECT p.id, c.cost, c.weight FROM product p JOIN demo_catalogue c ON c.name = p.name
                     WHERE p.shop_id = v_shop AND c.weight >= 6 LOOP
        PERFORM sp_receive_stock(gen_random_uuid(), v_pick.id, 4 + v_pick.weight,
                                 round(v_pick.cost * (0.9 + random() * 0.25)::numeric / 10) * 10,
                                 v_owner, (v_day::timestamp + time '08:15') AT TIME ZONE v_tz, 'Bale from Gikomba (demo)');
      END LOOP;
    END IF;

    -- who is on the till today
    v_staff := CASE WHEN v_day < v_today - 35 THEN v_old
                    WHEN extract(isodow FROM v_day) IN (1,3,5) THEN v_att1
                    ELSE v_att2 END;
    v_open := (v_day::timestamp + time '09:00') AT TIME ZONE v_tz;
    CONTINUE WHEN v_open > now();                                            -- today, before opening

    INSERT INTO shift (staff_id, shop_id, opened_at, opening_float) VALUES (v_staff, v_shop, v_open, 2000)
      RETURNING id INTO v_shift;
    PERFORM set_config('app.staff_id', v_staff::text, false);

    -- 3 to 9 sales, busier on Fridays and Saturdays
    v_n := 3 + floor(random() * 5)::int + CASE WHEN extract(isodow FROM v_day) IN (5,6) THEN 2 ELSE 0 END;
    FOR v_i IN 1..v_n LOOP
      v_at := v_open + make_interval(mins => 60 + floor(random() * 600)::int);
      CONTINUE WHEN v_at > now() - interval '5 minutes';

      -- 1 to 3 lines, weighted towards the popular items, only what is actually in stock
      v_lines := '[]'::jsonb; v_total := 0;
      FOR v_pick IN
        SELECT p.id, p.sell_price, s.on_hand
          FROM product p JOIN demo_catalogue c ON c.name = p.name
          JOIN LATERAL (SELECT COALESCE(SUM(qty_delta), 0) AS on_hand FROM stock_movement m WHERE m.product_id = p.id) s ON true
         WHERE p.shop_id = v_shop AND c.weight > 0 AND s.on_hand > 0
         ORDER BY random() / c.weight
         LIMIT 1 + floor(random() * 2.2)::int
      LOOP
        v_q := LEAST(v_pick.on_hand, CASE WHEN random() < 0.2 THEN 2 ELSE 1 END);
        v_lines := v_lines || jsonb_build_object('product_id', v_pick.id, 'qty', v_q, 'unit_price', v_pick.sell_price);
        v_total := v_total + v_q * v_pick.sell_price;
      END LOOP;
      CONTINUE WHEN jsonb_array_length(v_lines) = 0;

      -- every eighth sale or so gets a small discount for a regular
      v_disc := CASE WHEN random() < 0.12 AND v_total >= 1000 THEN 100 ELSE 0 END;
      v_cust := v_names[1 + floor(random() * array_length(v_names, 1))::int];
      v_ref := v_ref + 1;

      -- about 55% M-Pesa, 39% cash, 6% on credit (half paid now, rest owed)
      v_pays := CASE
        WHEN random() < 0.55 THEN jsonb_build_array(jsonb_build_object('client_uuid', gen_random_uuid(), 'method', 'mpesa',
                                  'amount', v_total - v_disc, 'mpesa_ref', 'DEMO' || v_ref))
        WHEN random() < 0.87 THEN jsonb_build_array(jsonb_build_object('client_uuid', gen_random_uuid(), 'method', 'cash',
                                  'amount', v_total - v_disc))
        ELSE jsonb_build_array(jsonb_build_object('client_uuid', gen_random_uuid(), 'method', 'cash',
                                  'amount', round((v_total - v_disc) / 2 / 50) * 50))
      END;
      IF (v_pays -> 0 ->> 'amount')::numeric < v_total - v_disc AND v_cust = 'Walk-in' THEN v_cust := 'Njoroge'; END IF;

      BEGIN
        PERFORM sp_record_sale(gen_random_uuid(), v_staff, v_lines, v_pays, v_cust,
                               CASE WHEN (v_pays -> 0 ->> 'amount')::numeric < v_total - v_disc
                                    THEN '2547' || lpad((10000000 + floor(random() * 89999999))::text, 8, '0') END,
                               v_at, NULL, v_disc, CASE WHEN v_disc > 0 THEN 'Regular customer' END);
      EXCEPTION WHEN others THEN
        RAISE NOTICE 'demo sale skipped on %: %', v_day, SQLERRM;          -- e.g. sold out; keep going
      END;
    END LOOP;

    -- close the shift, except today's, which is left open so the demo can carry on selling.
    -- Counted cash is honest most days; twice it comes up short, so the owner has a variance to see.
    IF v_day < v_today THEN
      SELECT COALESCE(SUM(amount), 0) INTO v_cash FROM payment WHERE shift_id = v_shift AND method = 'cash';
      v_out := CASE WHEN v_day IN (v_today - 9, v_today - 23) THEN 200 ELSE 0 END;
      UPDATE shift SET closed_at = (v_day::timestamp + time '20:05') AT TIME ZONE v_tz,
                       counted_cash = 2000 + v_cash - v_out,
                       close_note = CASE WHEN v_out > 0 THEN 'Till was short, will check with the owner' END
       WHERE id = v_shift;
    END IF;
  END LOOP;

  -- the former attendant has history, so they cannot be deleted: they are deactivated instead
  UPDATE staff SET active = false WHERE id = v_old;

  -- ---------------------------------------------------------------- owner's actions
  PERFORM set_config('app.staff_id', v_owner::text, false);

  -- a price change (logged by the product_price_logged trigger, dated today)
  UPDATE product SET sell_price = 1000 WHERE shop_id = v_shop AND name = 'Khaki Chinos';

  -- two write-offs
  INSERT INTO stock_movement (client_uuid, product_id, qty_delta, reason, staff_id, shop_id, occurred_at, note)
  SELECT gen_random_uuid(), id, -1, 'write_off', v_owner, v_shop, now() - interval '12 days', 'Torn seam, not sellable'
    FROM product WHERE shop_id = v_shop AND name = 'Official Shirts (White)';
  INSERT INTO stock_movement (client_uuid, product_id, qty_delta, reason, staff_id, shop_id, occurred_at, note)
  SELECT gen_random_uuid(), id, -2, 'write_off', v_owner, v_shop, now() - interval '3 days', 'Stained in storage'
    FROM product WHERE shop_id = v_shop AND name = 'Polo T-Shirts';

  -- two voids: one M-Pesa sale entered twice by mistake, one cash sale returned with a refund
  SELECT s.id INTO v_sale FROM sale s JOIN payment p ON p.sale_id = s.id
   WHERE s.shop_id = v_shop AND p.method = 'mpesa' AND s.occurred_at < now() - interval '6 days'
   ORDER BY s.occurred_at DESC LIMIT 1;
  IF v_sale IS NOT NULL THEN PERFORM sp_void_sale(v_sale, v_owner, 'Entered twice by mistake', NULL); END IF;

  SELECT s.id, p.amount INTO v_sale, v_cash FROM sale s JOIN payment p ON p.sale_id = s.id
   WHERE s.shop_id = v_shop AND p.method = 'cash' AND s.status = 'complete'
     AND (s.occurred_at AT TIME ZONE v_tz)::date = v_today - 1
   ORDER BY s.occurred_at LIMIT 1;
  IF v_sale IS NOT NULL THEN PERFORM sp_void_sale(v_sale, v_owner, 'Customer returned it: wrong size', v_cash); END IF;

  -- cash leaving the till: weekly bank drops (older than the app's 48-hour limit on
  -- cash-outs, so written straight into the ledger as history) and one recent supplier
  -- payment through the real procedure
  FOR v_i IN 1..5 LOOP
    v_day := v_today - (v_i * 7) + 1;
    CONTINUE WHEN extract(isodow FROM v_day) = 7;
    INSERT INTO cash_out (client_uuid, shop_id, amount, reason, note, staff_id, occurred_at, created_at)
    VALUES (gen_random_uuid(), v_shop, 5000, 'bank_drop', 'Weekly banking', v_owner,
            (v_day::timestamp + time '19:30') AT TIME ZONE v_tz, (v_day::timestamp + time '19:30') AT TIME ZONE v_tz);
  END LOOP;
  PERFORM sp_record_cash_out(gen_random_uuid(), 1500, 'supplier', 'Hangers and bags', now() - interval '20 hours');

  -- day counts for most of the last fortnight (the owner may count back 60 days)
  FOR v_day IN SELECT generate_series(v_today - 14, v_today - 1, interval '1 day')::date LOOP
    CONTINUE WHEN extract(isodow FROM v_day) = 7 OR v_day = v_today - 5;    -- one missed count to show the gap
    SELECT COALESCE(SUM(p.amount), 0) INTO v_cash FROM payment p
     WHERE p.shop_id = v_shop AND p.method = 'cash'
       AND (p.received_at AT TIME ZONE v_tz)::date = v_day;
    PERFORM sp_record_day_count(gen_random_uuid(), 2000 + v_cash, now(), v_day);
  END LOOP;

  -- a debtor pays part of what they owe, and one small debt is written off as a discount
  SELECT sale_id, balance INTO v_sale, v_cash FROM v_debtors ORDER BY balance DESC LIMIT 1;
  IF v_sale IS NOT NULL THEN
    INSERT INTO payment (sale_id, client_uuid, method, amount, staff_id, shop_id, mpesa_ref, received_at)
    VALUES (v_sale, gen_random_uuid(), 'mpesa', round(v_cash / 2 / 50) * 50, v_owner, v_shop, 'DEMOPAY001', now() - interval '2 days');
  END IF;
  SELECT sale_id, balance INTO v_sale, v_cash FROM v_debtors ORDER BY balance ASC LIMIT 1;
  IF v_sale IS NOT NULL AND v_cash <= 600 THEN
    PERFORM sp_waive_debt(gen_random_uuid(), v_sale, v_owner, v_cash, 'Loyal customer, balance forgiven');
  END IF;

  -- recurring bills (27_recurring_bills.sql), started last month. Written directly because this
  -- script has no owner session; the app itself only lets a template start this month or later.
  -- KPLC changes every month, so its bills are estimates the owner confirms when paying. Market
  -- levy has no bill for this month below: the first dashboard open generates it, live.
  INSERT INTO bill_template (shop_id, name, amount, amount_varies, due_day, every_n_months, start_period, created_by) VALUES
    (v_shop, 'Shop Rent',          25000, false,  5, 1, date_trunc('month', v_today - 30)::date, v_owner),
    (v_shop, 'Electricity (KPLC)',   800, true,  10, 1, date_trunc('month', v_today - 30)::date, v_owner),
    (v_shop, 'Market levy',          300, false,  5, 1, date_trunc('month', v_today - 30)::date, v_owner)
  ON CONFLICT DO NOTHING;

  -- bills: last month settled, this month partly open (one overdue); WiFi is a one-off
  INSERT INTO bill (shop_id, period, name, amount, due_date, paid_at, paid_by, template_id, amount_estimated)
  SELECT v_shop, b.period, b.name, b.amount, b.due_date, b.paid_at, b.paid_by,
         (SELECT t.id FROM bill_template t WHERE t.shop_id = v_shop AND t.name = b.name), b.estimated
    FROM (VALUES
    (date_trunc('month', v_today - 30)::date, 'Shop Rent',          25000, date_trunc('month', v_today - 30)::date + 4, now() - interval '28 days', v_owner, false),
    (date_trunc('month', v_today - 30)::date, 'Electricity (KPLC)',   800, date_trunc('month', v_today - 30)::date + 9, now() - interval '25 days', v_owner, false),
    (date_trunc('month', v_today - 30)::date, 'Market levy',          300, date_trunc('month', v_today - 30)::date + 4, now() - interval '28 days', v_owner, false),
    (date_trunc('month', v_today)::date,      'Shop Rent',          25000, date_trunc('month', v_today)::date + 34,     NULL::timestamptz, NULL::uuid, false),
    (date_trunc('month', v_today)::date,      'Electricity (KPLC)',   800, v_today - 2,                                  NULL, NULL, true),
    (date_trunc('month', v_today)::date,      'WiFi / Internet',     1500, v_today + 5,                                  NULL, NULL, false)
    ) AS b(period, name, amount, due_date, paid_at, paid_by, estimated)
  ON CONFLICT DO NOTHING;

  -- one report day-pass waiting for the operator, so the approval page has something to show
  PERFORM sp_request_report('DEMO123456');
END $$;

-- ------------------------------------------------------------------ sandbox shop: clean start
DO $$
DECLARE
  v_owner constant uuid := 'd0000000-0000-4000-8000-0000000b0201';
  v_pick  record;
  v_pid   uuid;
BEGIN
  PERFORM set_config('app.staff_id', v_owner::text, false);
  FOR v_pick IN SELECT * FROM (VALUES
      ('Practice Shirt', 'Shirts', 500, 200, 10),
      ('Practice Trousers', 'Official', 800, 400, 10),
      ('Practice Jeans', 'Casual', 1200, 600, 6),
      ('Practice Socks', 'Accessories', 150, 50, 20)) AS t(name, category, price, cost, qty)
  LOOP
    INSERT INTO product (shop_id, name, category, sell_price, reorder_level)
    VALUES ('d0000000-0000-4000-8000-00000000b001', v_pick.name, v_pick.category, v_pick.price, 2)
    RETURNING id INTO v_pid;
    PERFORM sp_receive_stock(gen_random_uuid(), v_pid, v_pick.qty, v_pick.cost, v_owner,
                             now() - interval '1 day', 'Opening stock (practice)');
  END LOOP;
END $$;

SELECT set_config('app.staff_id', '', false);

COMMIT;

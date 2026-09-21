-- ============================================================================
-- GentsThriftKe — day-close acceptance tests (psql only, rolled back at the end)
--
-- Self-contained: makes its own shops and staff, so it does not depend on the
-- older sections of 99_test.sql. Run against a THROWAWAY database only:
--   psql "$ADMIN_DATABASE_URL" -f 99_test_dayclose.sql
-- Sections are added release by release (2a settings, 2b cash out, ...).
-- ============================================================================

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got = want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 56) || 'got ' || COALESCE(got::text,'null')
      || '  want ' || COALESCE(want::text,'null');
$$;

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;

\set sz 'e0000001-0000-4000-8000-000000000001'
\set sw 'e0000002-0000-4000-8000-000000000002'
\set zo 'e1000001-0000-4000-8000-000000000001'
\set za 'e1000002-0000-4000-8000-000000000002'
\set wo 'e1000003-0000-4000-8000-000000000003'

INSERT INTO shop (id, name, default_float) VALUES
  (:'sz', 'Close Test Shop Z', 1000),
  (:'sw', 'Close Test Shop W',    0);
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id) VALUES
  (:'zo', 'Z Owner',     '254722000001', 'owner',     crypt('1234', gen_salt('bf')), :'sz'),
  (:'za', 'Z Attendant', '254722000002', 'attendant', crypt('5678', gen_salt('bf')), :'sz'),
  (:'wo', 'W Owner',     '254722000003', 'owner',     crypt('1234', gen_salt('bf')), :'sw');

\echo ''
\echo '=== 2a  shop settings ==============================================='

\echo '    --- defaults on a shop nobody configured ---'
SELECT t('default close time is 22:00',  (SELECT (close_time = time '22:00')::int FROM shop WHERE id = :'sw'), 1);
SELECT t('default open time is 09:00',   (SELECT (open_time  = time '09:00')::int FROM shop WHERE id = :'sw'), 1);
SELECT t('default trading days Mon-Sat', (SELECT cardinality(trading_days) FROM shop WHERE id = :'sw'), 6);
SELECT t('default timezone is Nairobi',  (SELECT (timezone = 'Africa/Nairobi')::int FROM shop WHERE id = :'sw'), 1);
SELECT t('no report email by default',   (SELECT (report_email IS NULL)::int FROM shop WHERE id = :'sw'), 1);

\echo '    --- shop Z owner saves settings through the function ---'
SELECT set_config('app.staff_id', :'zo', true);
SET LOCAL ROLE gt_owner;

SELECT t('setter returns the saved float',
         (sp_update_shop_settings('Owner@Example.com ', 1500, '09:30', '21:30', ARRAY[1,2,3,4,5,6])->>'default_float')::numeric, 1500);
SELECT t('email is trimmed and lower-cased',
         (SELECT (report_email = 'owner@example.com')::int FROM shop WHERE id = :'sz'), 1);
SELECT t('open time saved',   (SELECT (open_time  = time '09:30')::int FROM shop WHERE id = :'sz'), 1);
SELECT t('close time saved',  (SELECT (close_time = time '21:30')::int FROM shop WHERE id = :'sz'), 1);
SELECT t('days saved (Mon-Sat)', (SELECT cardinality(trading_days) FROM shop WHERE id = :'sz'), 6);
SELECT t('the day summary uses the new float',
         (fn_day_summary('2026-03-10')->'cash'->>'opening_float')::numeric, 1500);
SELECT t('a blank email clears it',
         (sp_update_shop_settings('  ', 1000, '09:00', '22:00', ARRAY[1,2,3,4,5,6])->>'report_email' IS NULL)::int, 1);
SELECT t('float went back to 1000',
         (fn_day_summary('2026-03-10')->'cash'->>'opening_float')::numeric, 1000);
SELECT t('days de-duplicated', jsonb_array_length(sp_update_shop_settings(NULL, 1000, '09:00', '22:00', ARRAY[6,1,1,7])->'trading_days'), 3);
SELECT sp_update_shop_settings(NULL, 1000, '09:00', '22:00', ARRAY[1,2,3,4,5,6]);

\echo '    --- bad input is refused with a plain message ---'
DO $$ BEGIN
  PERFORM sp_update_shop_settings('not-an-email', 1000, '09:00', '22:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  bad email accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  bad email refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings('a@b.co, c@d.co', 1000, '09:00', '22:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  two emails accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a list of emails refused (one address only)'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, -1, '09:00', '22:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  negative float accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  negative float refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '09:00', '22:00', ARRAY[]::integer[]);
  RAISE NOTICE 'FAIL  no trading days accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  empty trading days refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '09:00', '22:00', ARRAY[0,8]);
  RAISE NOTICE 'FAIL  day 0 / 8 accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  days outside 1-7 refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '22:00', '09:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  close before open accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  closing before opening refused'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '09:00', '23:45', ARRAY[1]);
  RAISE NOTICE 'FAIL  close after 23:30 accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  closing after 23:30 refused'; END $$;

\echo '    --- owners stay read-only on the shop table ---'
DO $$ BEGIN
  UPDATE shop SET default_float = 9 WHERE id = current_shop();
  RAISE NOTICE 'FAIL  owner updated shop directly';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  owner cannot UPDATE shop directly'; END $$;

\echo '    --- the settings audit row carries no email address ---'
RESET ROLE;
SELECT t('audit rows never mention an email address',
         (SELECT count(*) FROM audit_log WHERE table_name = 'shop' AND action = 'SETTINGS'
            AND (before::text ~ '@' OR after::text ~ '@'))::numeric, 0);
SELECT t('audit rows were written for the saves above',
         (SELECT (count(*) >= 4)::int FROM audit_log WHERE table_name = 'shop' AND action = 'SETTINGS' AND row_id = :'sz'), 1);

\echo '    --- shop W owner cannot touch shop Z ---'
SELECT set_config('app.staff_id', :'wo', true);
SET LOCAL ROLE gt_owner;
SELECT sp_update_shop_settings('w@shop.co', 250, '08:00', '20:00', ARRAY[1,2,3]);
RESET ROLE;
SELECT t('shop W saved its own float', (SELECT default_float FROM shop WHERE id = :'sw'), 250);
SELECT t('shop Z float untouched by W', (SELECT default_float FROM shop WHERE id = :'sz'), 1000);
SELECT t('shop Z email untouched by W', (SELECT (report_email IS NULL)::int FROM shop WHERE id = :'sz'), 1);
SELECT t('shop Z hours untouched by W', (SELECT (close_time = time '22:00')::int FROM shop WHERE id = :'sz'), 1);

\echo '    --- the attendant cannot read settings or change them ---'
SELECT set_config('app.staff_id', :'za', true);
SET LOCAL ROLE gt_attendant;
SELECT t('attendant can still read the shop name', (SELECT count(name) FROM shop), 1);
DO $$ BEGIN
  PERFORM default_float FROM shop;
  RAISE NOTICE 'FAIL  attendant read default_float';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot read default_float'; END $$;
DO $$ BEGIN
  PERFORM report_email FROM shop;
  RAISE NOTICE 'FAIL  attendant read report_email';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot read report_email'; END $$;
DO $$ BEGIN
  PERFORM * FROM shop;
  RAISE NOTICE 'FAIL  attendant SELECT * FROM shop worked';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot SELECT * FROM shop'; END $$;
DO $$ BEGIN
  PERFORM sp_update_shop_settings(NULL, 0, '09:00', '22:00', ARRAY[1]);
  RAISE NOTICE 'FAIL  attendant changed settings';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot change settings'; END $$;
RESET ROLE;

\echo ''
\echo '=== 2b  cash out, refunds, honest expected cash ====================='
\echo '    shop Z float 1000. 10 Mar: S1 1500 cash; S2 2000 (500 cash + 1500 M-Pesa);'
\echo '    S3 1000 cash voided 10 Mar (refunded); S4 800 cash sold 9 Mar, voided 10 Mar'
\echo '    (not refunded); S5 300 cash on Sunday 15 Mar.'

RESET ROLE;
INSERT INTO product (name, category, sell_price, shop_id) VALUES ('ZTee', 'Casual', 500, :'sz');

INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note) VALUES
  (gen_random_uuid(), :'zo', :'sz', '2026-03-10 09:00+03', 'dc-S1'),
  (gen_random_uuid(), :'zo', :'sz', '2026-03-10 10:00+03', 'dc-S2'),
  (gen_random_uuid(), :'zo', :'sz', '2026-03-15 10:00+03', 'dc-S5');
INSERT INTO sale (client_uuid, staff_id, shop_id, occurred_at, note, status, voided_by, voided_at, void_reason) VALUES
  (gen_random_uuid(), :'zo', :'sz', '2026-03-10 11:00+03', 'dc-S3', 'void', :'zo', '2026-03-10 15:00+03', 'test'),
  (gen_random_uuid(), :'zo', :'sz', '2026-03-09 12:00+03', 'dc-S4', 'void', :'zo', '2026-03-10 16:00+03', 'test');
INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
SELECT s.id, (SELECT id FROM product WHERE name = 'ZTee' AND shop_id = :'sz'), 1, v.price, 100
  FROM (VALUES ('dc-S1',1500),('dc-S2',2000),('dc-S3',1000),('dc-S4',800),('dc-S5',300)) v(note, price)
  JOIN sale s ON s.note = v.note AND s.shop_id = :'sz';
INSERT INTO payment (sale_id, client_uuid, method, amount, received_at, staff_id, shop_id)
SELECT s.id, gen_random_uuid(), v.method::pay_method, v.amount, v.at::timestamptz, s.staff_id, s.shop_id
  FROM (VALUES ('dc-S1','cash',1500,'2026-03-10 09:00+03'),
               ('dc-S2','cash', 500,'2026-03-10 10:00+03'),
               ('dc-S2','mpesa',1500,'2026-03-10 10:00+03'),
               ('dc-S3','cash',1000,'2026-03-10 11:00+03'),
               ('dc-S4','cash', 800,'2026-03-09 12:00+03'),
               ('dc-S5','cash', 300,'2026-03-15 10:00+03')) v(note, method, amount, at)
  JOIN sale s ON s.note = v.note AND s.shop_id = :'sz';
-- the refund of S3, a bank drop and a supplier payment, all on 10 Mar
INSERT INTO cash_out (client_uuid, shop_id, amount, reason, note, sale_id, staff_id, occurred_at)
SELECT gen_random_uuid(), :'sz', 1000, 'refund', 'Void: test', s.id, :'zo', '2026-03-10 15:00+03'
  FROM sale s WHERE s.note = 'dc-S3' AND s.shop_id = :'sz';
INSERT INTO cash_out (client_uuid, shop_id, amount, reason, staff_id, occurred_at) VALUES
  (gen_random_uuid(), :'sz', 2000, 'bank_drop', :'zo', '2026-03-10 18:00+03');
INSERT INTO cash_out (client_uuid, shop_id, amount, reason, note, staff_id, occurred_at) VALUES
  (gen_random_uuid(), :'sz', 300, 'supplier', 'water', :'zo', '2026-03-10 19:00+03');

CREATE FUNCTION dcs(d date, path text) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT (fn_day_summary(d) #>> string_to_array(path, ','))::numeric $$;

\echo '    --- shop Z owner, Tuesday 10 Mar ---'
SELECT set_config('app.staff_id', :'zo', true);
SET LOCAL ROLE gt_owner;
SELECT t('10 Mar sales count (voids excluded)',   dcs('2026-03-10','sales,count'), 2);
SELECT t('10 Mar sales total',                    dcs('2026-03-10','sales,total'), 3500);
SELECT t('10 Mar money in cash (voided excluded)', dcs('2026-03-10','money_in,all,cash'), 2000);
SELECT t('10 Mar money in M-Pesa',                dcs('2026-03-10','money_in,all,mpesa'), 1500);
SELECT t('10 Mar money in total',                 dcs('2026-03-10','money_in,all,total'), 3500);
SELECT t('10 Mar cash in',                        dcs('2026-03-10','cash,cash_in'), 2000);
SELECT t('10 Mar cash on sales void now',         dcs('2026-03-10','cash,voided_cash_in'), 1000);
SELECT t('10 Mar cash out total',                 dcs('2026-03-10','cash,cash_out'), 3300);
SELECT t('10 Mar refunds',                        dcs('2026-03-10','cash,refunds'), 1000);
SELECT t('10 Mar cash-out entries',               dcs('2026-03-10','cash,cash_out_count'), 3);
SELECT t('10 Mar expected = 1000+2000+1000-3300', dcs('2026-03-10','cash,expected'), 700);
SELECT t('10 Mar voids count (by voided_at)',     dcs('2026-03-10','voids,count'), 2);
SELECT t('10 Mar voids value',                    dcs('2026-03-10','voids,value'), 1800);
\echo '    --- Monday 9 Mar: only the cash of a sale that was voided later ---'
SELECT t('9 Mar sales count',                     dcs('2026-03-09','sales,count'), 0);
SELECT t('9 Mar cash in',                         dcs('2026-03-09','cash,cash_in'), 0);
SELECT t('9 Mar cash on sales void now',          dcs('2026-03-09','cash,voided_cash_in'), 800);
SELECT t('9 Mar expected = 1000+0+800',           dcs('2026-03-09','cash,expected'), 1800);
\echo '    --- Sunday 15 Mar and an empty day ---'
SELECT t('Sunday expected = 1000+300',            dcs('2026-03-15','cash,expected'), 1300);
SELECT t('empty day cash out is 0 not null',      dcs('2026-03-20','cash,cash_out'), 0);
SELECT t('empty day expected = float only',       dcs('2026-03-20','cash,expected'), 1000);
\echo '    --- owner reads the list; history cannot be edited ---'
SELECT t('owner sees the 3 cash-out rows on the table',
         (SELECT count(*) FROM cash_out WHERE occurred_at::date IN ('2026-03-10')), 3);

\echo '    --- refunds through sp_void_sale (dated today, so nothing above changes) ---'
RESET ROLE;
INSERT INTO sale (client_uuid, staff_id, shop_id, note) VALUES
  (gen_random_uuid(), :'zo', :'sz', 'dc-T1'), (gen_random_uuid(), :'zo', :'sz', 'dc-T2'), (gen_random_uuid(), :'zo', :'sz', 'dc-T3');
INSERT INTO sale_line (sale_id, product_id, qty, unit_price, unit_cost)
SELECT s.id, (SELECT id FROM product WHERE name = 'ZTee' AND shop_id = :'sz'), 1, v.price, 100
  FROM (VALUES ('dc-T1',400),('dc-T2',200),('dc-T3',100)) v(note, price)
  JOIN sale s ON s.note = v.note AND s.shop_id = :'sz';
INSERT INTO payment (sale_id, client_uuid, method, amount, staff_id, shop_id)
SELECT s.id, gen_random_uuid(), 'cash', v.amount, s.staff_id, s.shop_id
  FROM (VALUES ('dc-T1',400),('dc-T2',200),('dc-T3',100)) v(note, amount)
  JOIN sale s ON s.note = v.note AND s.shop_id = :'sz';
SELECT set_config('app.staff_id', :'zo', true);
SET LOCAL ROLE gt_owner;
SELECT t('today, three cash sales: 1000 + 700',  (fn_day_summary(NULL)->'cash'->>'expected')::numeric, 1700);
SELECT sp_void_sale((SELECT id FROM sale WHERE note = 'dc-T1'), :'zo', 'x', 400);
SELECT t('T1 voided with a 400 refund: 1700 - 400',  (fn_day_summary(NULL)->'cash'->>'expected')::numeric, 1300);
SELECT t('...and it shows as a 400 refund',          (fn_day_summary(NULL)->'cash'->>'refunds')::numeric, 400);
SELECT sp_void_sale((SELECT id FROM sale WHERE note = 'dc-T2'), :'zo', 'mistake, no refund');
SELECT t('T2 voided with no refund: cash stays in the drawer', (fn_day_summary(NULL)->'cash'->>'expected')::numeric, 1300);
DO $$ BEGIN
  PERFORM sp_void_sale((SELECT id FROM sale WHERE note = 'dc-T3'), current_staff(), 'x', 150);
  RAISE NOTICE 'FAIL  refund above the cash paid accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a refund above the cash paid is refused'; END $$;
SELECT t('...and that sale is still complete after the failed void',
         (SELECT (status = 'complete')::int FROM sale WHERE note = 'dc-T3'), 1);
DO $$ BEGIN
  PERFORM sp_void_sale((SELECT id FROM sale WHERE note = 'dc-T1'), current_staff(), 'again');
  RAISE NOTICE 'FAIL  voided the same sale twice';
EXCEPTION WHEN raise_exception THEN RAISE NOTICE 'PASS  a second void of the same sale is refused'; END $$;
DO $$ BEGIN
  PERFORM sp_void_sale((SELECT id FROM sale WHERE note = 'dc-T3'), current_staff(), 'x', 0);
  RAISE NOTICE 'PASS  a zero refund voids without a cash-out';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'FAIL  zero refund void failed: %', SQLERRM; END $$;
SELECT t('zero refund made no cash-out row', (fn_day_summary(NULL)->'cash'->>'cash_out_count')::numeric, 1);
DO $$ BEGIN
  PERFORM sp_void_sale((SELECT id FROM sale WHERE note = 'dc-S5'), gen_random_uuid(), 'x');
  RAISE NOTICE 'FAIL  void accepted another actor id';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  a void cannot claim to be someone else'; END $$;

\echo '    --- cash out through the function, by the attendant ---'
SELECT set_config('app.staff_id', :'za', true);
SET LOCAL ROLE gt_attendant;
SELECT sp_record_cash_out('e2000000-0000-4000-8000-000000000001', 50, 'supplier', 'tea', now());
SELECT sp_record_cash_out('e2000000-0000-4000-8000-000000000001', 50, 'supplier', 'tea', now());
DO $$ BEGIN
  PERFORM sp_record_cash_out(gen_random_uuid(), 10, 'refund');
  RAISE NOTICE 'FAIL  attendant recorded a refund';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  the function refuses reason refund'; END $$;
DO $$ BEGIN
  PERFORM sp_record_cash_out(gen_random_uuid(), 10, 'other');
  RAISE NOTICE 'FAIL  other without a note accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  other needs a note'; END $$;
DO $$ BEGIN
  PERFORM sp_record_cash_out(gen_random_uuid(), 0, 'bill');
  RAISE NOTICE 'FAIL  zero amount accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a zero amount is refused'; END $$;
DO $$ BEGIN
  PERFORM sp_record_cash_out(gen_random_uuid(), 10, 'bill', NULL, now() - interval '3 days');
  RAISE NOTICE 'FAIL  a 3-day-old cash out accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a cash out older than 48 hours is refused'; END $$;
DO $$ BEGIN
  PERFORM 1 FROM cash_out;
  RAISE NOTICE 'FAIL  attendant read the cash_out table';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot read cash-out records'; END $$;
DO $$ BEGIN
  DELETE FROM cash_out;
  RAISE NOTICE 'FAIL  attendant deleted cash-out records';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot delete cash-out records'; END $$;
DO $$ BEGIN
  PERFORM fn_day_summary('2026-03-10');
  RAISE NOTICE 'FAIL  attendant ran the day summary';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant still cannot run the day summary'; END $$;
DO $$ BEGIN
  PERFORM sp_void_sale((SELECT id FROM sale WHERE note = 'dc-S5'), current_staff(), 'x');
  RAISE NOTICE 'FAIL  attendant voided a sale';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot void a sale'; END $$;
RESET ROLE;
SELECT t('replaying the same client_uuid made one row',
         (SELECT count(*) FROM cash_out WHERE client_uuid = 'e2000000-0000-4000-8000-000000000001'), 1);
SELECT t('the row is stamped with the attendant and shop Z',
         (SELECT (staff_id = :'za' AND shop_id = :'sz')::int FROM cash_out WHERE client_uuid = 'e2000000-0000-4000-8000-000000000001'), 1);
DO $$ BEGIN
  UPDATE cash_out SET amount = 1;
  RAISE NOTICE 'FAIL  a cash-out row was edited';
EXCEPTION WHEN raise_exception THEN RAISE NOTICE 'PASS  cash-out rows can never be edited'; END $$;
DO $$ BEGIN
  DELETE FROM cash_out;
  RAISE NOTICE 'FAIL  a cash-out row was deleted';
EXCEPTION WHEN raise_exception THEN RAISE NOTICE 'PASS  cash-out rows can never be deleted'; END $$;

\echo '    --- shop W sees none of shop Z ---'
SELECT set_config('app.staff_id', :'wo', true);
SET LOCAL ROLE gt_owner;
SELECT t('W sees no cash-out rows',            (SELECT count(*) FROM cash_out), 0);
SELECT t('W 10 Mar cash out',                  dcs('2026-03-10','cash,cash_out'), 0);
SELECT t('W 10 Mar sales',                     dcs('2026-03-10','sales,count'), 0);
SELECT t('W 10 Mar expected = its own float',  dcs('2026-03-10','cash,expected'), 250);
DO $$ BEGIN
  PERFORM sp_void_sale((SELECT id FROM sale WHERE note = 'dc-S5' LIMIT 1), current_staff(), 'x');
  RAISE NOTICE 'FAIL  W owner voided a shop Z sale';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'PASS  W owner cannot void a shop Z sale'; END $$;
RESET ROLE;
DROP FUNCTION dcs(date, text);

\echo ''
\echo '=== 2c  day count and variance ======================================'
\echo '    today in shop Z (from the 2b steps): float 1000 + voided cash 700 - cash out 450 = 1250'

RESET ROLE;
\echo '    --- the attendant counts the till; nothing but "recorded" comes back ---'
SELECT set_config('app.staff_id', :'za', true);
SET LOCAL ROLE gt_attendant;
SELECT t('attendant count returns exactly one key',
         (SELECT count(*) FROM jsonb_object_keys(sp_record_day_count('e3000000-0000-4000-8000-000000000001', 1150))), 1);
SELECT t('...and it is "recorded"',
         (sp_record_day_count('e3000000-0000-4000-8000-000000000001', 1150)->>'recorded' = 'true')::int, 1);
DO $$ BEGIN
  PERFORM sp_record_day_count(gen_random_uuid(), 900);
  RAISE NOTICE 'FAIL  attendant counted the same day twice';
EXCEPTION WHEN raise_exception THEN RAISE NOTICE 'PASS  a second count by the attendant is refused'; END $$;
DO $$ BEGIN
  PERFORM sp_record_day_count(gen_random_uuid(), 100, now(), '2026-03-10');
  RAISE NOTICE 'FAIL  attendant chose a day';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  an attendant cannot pick the day'; END $$;
DO $$ BEGIN
  PERFORM sp_record_day_count(gen_random_uuid(), 100, now() - interval '3 days');
  RAISE NOTICE 'FAIL  attendant counted a 3-day-old day';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  an attendant cannot count an old day'; END $$;
DO $$ BEGIN
  PERFORM sp_record_day_count(gen_random_uuid(), -5, now() - interval '1 day');
  RAISE NOTICE 'FAIL  negative count accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a negative count is refused'; END $$;
DO $$ BEGIN
  PERFORM 1 FROM shop_day;
  RAISE NOTICE 'FAIL  attendant read shop_day';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot read the counts table'; END $$;
DO $$ BEGIN
  PERFORM fn_day_core(current_shop(), NULL);
  RAISE NOTICE 'FAIL  attendant ran fn_day_core';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  attendant cannot run fn_day_core'; END $$;
RESET ROLE;
SELECT t('the count was stored once, as the attendant''s',
         (SELECT count(*) FROM shop_day WHERE shop_id = :'sz' AND counted_cash = 1150 AND counted_by = :'za'), 1);
SELECT t('...on today''s Nairobi date',
         (SELECT (day = (now() AT TIME ZONE 'Africa/Nairobi')::date)::int FROM shop_day WHERE shop_id = :'sz' AND counted_cash = 1150), 1);

\echo '    --- the owner sees the variance ---'
SELECT set_config('app.staff_id', :'zo', true);
SET LOCAL ROLE gt_owner;
SELECT t('expected today = 1000 + 700 - 450',       (fn_day_summary(NULL)->'cash'->>'expected')::numeric, 1250);
SELECT t('counted cash shown to the owner',         (fn_day_summary(NULL)->'count'->>'counted_cash')::numeric, 1150);
SELECT t('variance = 1150 - 1250',                  (fn_day_summary(NULL)->'count'->>'variance')::numeric, -100);
SELECT t('counted by the attendant',                (fn_day_summary(NULL)->'count'->>'counted_by_name' = 'Z Attendant')::int, 1);
SELECT t('a day never counted has a null count',    (jsonb_typeof(fn_day_summary('2026-03-15')->'count') = 'null')::int, 1);
SELECT t('10 Mar figures unchanged by the refactor', (fn_day_summary('2026-03-10')->'cash'->>'expected')::numeric, 700);
SELECT t('10 Mar sales total unchanged',            (fn_day_summary('2026-03-10')->'sales'->>'total')::numeric, 3500);
SELECT t('timezone is reported from the shop',      (fn_day_summary('2026-03-10')->>'timezone' = 'Africa/Nairobi')::int, 1);

\echo '    --- the owner corrects a count (audited) and counts other days ---'
SELECT sp_record_day_count(gen_random_uuid(), 1200);
SELECT t('recount: variance = 1200 - 1250',         (fn_day_summary(NULL)->'count'->>'variance')::numeric, -50);
SELECT sp_record_day_count(gen_random_uuid(), 1250,  now(), (now() AT TIME ZONE 'Africa/Nairobi')::date);
SELECT t('a matching count has zero variance',      (fn_day_summary(NULL)->'count'->>'variance')::numeric, 0);
SELECT sp_record_day_count(gen_random_uuid(), 1000, now(), (now() AT TIME ZONE 'Africa/Nairobi')::date - 1);
SELECT t('a quiet day: expected = float, variance 0',
         (fn_day_summary((now() AT TIME ZONE 'Africa/Nairobi')::date - 1)->'count'->>'variance')::numeric, 0);
DO $$ BEGIN
  PERFORM sp_record_day_count(gen_random_uuid(), 700, now(), '2026-03-10');
  RAISE NOTICE 'FAIL  owner counted a day 6 months old';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  even the owner cannot count a day older than 60 days'; END $$;
DO $$ BEGIN
  PERFORM sp_record_day_count(gen_random_uuid(), 700, now(), (now() AT TIME ZONE 'Africa/Nairobi')::date + 1);
  RAISE NOTICE 'FAIL  owner counted tomorrow';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a future day cannot be counted'; END $$;
RESET ROLE;
SELECT t('two corrections wrote two RECOUNT audit rows',
         (SELECT count(*) FROM audit_log WHERE table_name = 'shop_day' AND action = 'RECOUNT' AND row_id LIKE :'sz' || ':%'), 2);
-- older days: counts seeded directly (the 60-day rule only limits the function)
INSERT INTO shop_day (shop_id, day, counted_cash, counted_by, counted_at) VALUES
  (:'sz', '2026-03-10', 700,  :'zo', now()),
  (:'sz', '2026-03-09', 1900, :'zo', now());
SELECT set_config('app.staff_id', :'zo', true);
SET LOCAL ROLE gt_owner;
SELECT t('10 Mar counted 700 against expected 700: variance 0', (fn_day_summary('2026-03-10')->'count'->>'variance')::numeric, 0);
SELECT t('9 Mar counted 1900 against expected 1800: variance +100', (fn_day_summary('2026-03-09')->'count'->>'variance')::numeric, 100);
RESET ROLE;

\echo '    --- shop W cannot see shop Z''s counts ---'
SELECT set_config('app.staff_id', :'wo', true);
SET LOCAL ROLE gt_owner;
SELECT t('W owner reads no count rows',             (SELECT count(*) FROM shop_day), 0);
SELECT t('fn_day_core on shop Z gives W nothing',   (fn_day_core(:'sz', NULL) IS NULL)::int, 1);
SELECT t('W today has no count',                    (jsonb_typeof(fn_day_summary(NULL)->'count') = 'null')::int, 1);
RESET ROLE;

ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);

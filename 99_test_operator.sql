-- ============================================================================
-- GentsThriftKe -- operator key + phone approval acceptance tests
-- (psql only, rolled back at the end)
--
-- Run against a THROWAWAY database only:   psql "$ADMIN_DATABASE_URL" -f 99_test_operator.sql
-- ============================================================================

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got IS NOT DISTINCT FROM want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 62) || 'got ' || COALESCE(got::text,'null') || '  want ' || COALESCE(want::text,'null');
$$;
CREATE OR REPLACE FUNCTION tt(label text, got text, want text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got IS NOT DISTINCT FROM want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 62) || 'got ' || COALESCE(got,'null') || '  want ' || COALESCE(want,'null');
$$;

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;
DELETE FROM operator_secret;                              -- start with no key, whatever this database had

\set sp 'd0000001-0000-4000-8000-000000000001'
\set po 'd1000001-0000-4000-8000-000000000001'
\set pa 'd1000002-0000-4000-8000-000000000002'
\set k1 'ABCD-EFGH-JKLM-NPQR-STUV-WXYZ'
\set k2 'QQQQ-WWWW-EEEE-RRRR-TTTT-YYYY'

INSERT INTO shop (id, name) VALUES (:'sp', 'Operator Test Shop <b>P</b>');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id, active) VALUES
  (:'po', 'Op Owner',     '254755000001', 'owner',     crypt('1234', gen_salt('bf')), :'sp', true),
  (:'pa', 'Op Attendant', '254755000002', 'attendant', crypt('5678', gen_salt('bf')), :'sp', true);

CREATE FUNCTION must_fail(label text, stmt text, want_state text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'FAIL  ' || label || '  (no error)';
EXCEPTION WHEN OTHERS THEN
  RETURN CASE WHEN SQLSTATE = want_state THEN 'PASS  ' ELSE 'FAIL  ' END || rpad(label, 62) || SQLSTATE || ': ' || SQLERRM;
END $$;

\echo ''
\echo '=== no key set yet: nothing works, nothing leaks ==='
SET LOCAL ROLE gt_app;
SELECT must_fail('list refuses when no key exists',   $$SELECT sp_operator_report_list('ABCD-EFGH-JKLM-NPQR-STUV-WXYZ')$$, '42501');
SELECT must_fail('decide refuses when no key exists', $$SELECT sp_operator_report_decide('ABCD-EFGH-JKLM-NPQR-STUV-WXYZ', gen_random_uuid(), true, NULL)$$, '42501');
RESET ROLE;

\echo ''
\echo '=== setting the key (admin only) ==='
SELECT must_fail('a short key is refused',            $$SELECT sp_operator_set_key('short')$$, '23514');
SELECT must_fail('a missing key is refused',          $$SELECT sp_operator_set_key(NULL)$$, '23514');
SELECT tt('a good key is stored',                     (sp_operator_set_key(:'k1'))::text, '');
SELECT t ('exactly one key row',                      (SELECT count(*) FROM operator_secret)::int, 1);
SELECT t ('only a bcrypt hash is stored, never the key', (SELECT (key_hash LIKE '$2%' AND position('ABCD' in key_hash) = 0 AND key_hash <> :'k1')::int FROM operator_secret), 1);
SELECT t ('the key never reaches the audit log',      (SELECT count(*) FROM audit_log WHERE table_name = 'operator_secret' AND (before::text || after::text) ~* 'ABCD')::int, 0);
SELECT t ('...but the change is audited',             (SELECT count(*) FROM audit_log WHERE table_name = 'operator_secret' AND action = 'OPERATOR_KEY_SET')::int, 1);

\echo ''
\echo '=== a waiting payment, seen with the key ==='
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('owner sends an M-Pesa code',               (sp_request_report('OPR1234567'))->>'status', 'pending');
RESET ROLE;
SET LOCAL ROLE gt_app;
SELECT t ('the exact key lists the payment',          jsonb_array_length(sp_operator_report_list(:'k1')->'pending'), 1);
SELECT tt('...with the shop name (as plain text)',    sp_operator_report_list(:'k1')->'pending'->0->>'shop', 'Operator Test Shop <b>P</b>');
SELECT tt('...the owner',                             sp_operator_report_list(:'k1')->'pending'->0->>'owner', 'Op Owner');
SELECT tt('...the owner''s phone',                    sp_operator_report_list(:'k1')->'pending'->0->>'phone', '254755000001');
SELECT tt('...the code',                              sp_operator_report_list(:'k1')->'pending'->0->>'code', 'OPR1234567');
SELECT t ('...and the amount',                        (sp_operator_report_list(:'k1')->'pending'->0->>'amount')::numeric, 100);
SELECT t ('lower case and spaces instead of dashes are accepted', jsonb_array_length(sp_operator_report_list('abcd efgh jklm npqr stuv wxyz')->'pending'), 1);
SELECT t ('no dashes at all is accepted too',         jsonb_array_length(sp_operator_report_list('ABCDEFGHJKLMNPQRSTUVWXYZ')->'pending'), 1);
SELECT must_fail('a wrong key is refused',            $$SELECT sp_operator_report_list('QQQQ-WWWW-EEEE-RRRR-TTTT-YYYY')$$, '42501');
SELECT must_fail('one wrong character is refused',    $$SELECT sp_operator_report_list('ABCD-EFGH-JKLM-NPQR-STUV-WXYA')$$, '42501');
SELECT must_fail('an empty key is refused',           $$SELECT sp_operator_report_list('')$$, '42501');
SELECT must_fail('a missing key is refused',          $$SELECT sp_operator_report_list(NULL)$$, '42501');
SELECT must_fail('a key that is only a prefix is refused', $$SELECT sp_operator_report_list('ABCD-EFGH-JKLM')$$, '42501');
RESET ROLE;

\echo ''
\echo '=== deciding needs the key too ==='
SELECT id AS pid FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending' \gset
SET LOCAL ROLE gt_app;
SELECT must_fail('a wrong key cannot approve',        format($$SELECT sp_operator_report_decide('QQQQ-WWWW-EEEE-RRRR-TTTT-YYYY', %L::uuid, true, NULL)$$, :'pid'), '42501');
RESET ROLE;
SELECT tt('the payment is still waiting',             (SELECT status FROM report_purchase WHERE id = :'pid'::uuid), 'pending');
SET LOCAL ROLE gt_app;
SELECT must_fail('rejecting needs a reason',          format($$SELECT sp_operator_report_decide(%L, %L::uuid, false, '  ')$$, :'k1', :'pid'), 'P0001');
SELECT tt('the key approves it',                      (sp_operator_report_decide(:'k1', :'pid'::uuid, true, NULL))->>'status', 'approved');
SELECT must_fail('a second decision is refused',      format($$SELECT sp_operator_report_decide(%L, %L::uuid, false, 'no')$$, :'k1', :'pid'), 'P0001');
SELECT t ('nothing is waiting any more',              jsonb_array_length(sp_operator_report_list(:'k1')->'pending'), 0);
SELECT tt('the decision shows under recent',          sp_operator_report_list(:'k1')->'recent'->0->>'status', 'approved');
RESET ROLE;
SELECT tt('recorded as decided on the operator page', (SELECT decided_by FROM report_purchase WHERE id = :'pid'::uuid), 'operator page');
SELECT tt('the pass is for today, shop time',         (SELECT valid_on::text FROM report_purchase WHERE id = :'pid'::uuid), ((now() AT TIME ZONE 'Africa/Nairobi')::date)::text);
SELECT t ('the approval is audited',                  (SELECT count(*) FROM audit_log WHERE action = 'REPORT_APPROVED' AND row_id = :'pid' AND after->>'operator' = 'operator page')::int, 1);
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('the owner''s paid reports are open now',   (fn_report('year', NULL)->>'locked'), NULL);
RESET ROLE;

\echo ''
\echo '=== reject with a reason ==='
UPDATE report_purchase SET valid_on = valid_on - 1 WHERE id = :'pid'::uuid;
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('a new payment is sent the next day',       (sp_request_report('OPR7654321'))->>'status', 'pending');
RESET ROLE;
SELECT id AS pid2 FROM report_purchase WHERE shop_id = :'sp' AND status = 'pending' \gset
SET LOCAL ROLE gt_app;
SELECT tt('rejected with a note',                     (sp_operator_report_decide(:'k1', :'pid2'::uuid, false, 'Amount received was KES 50'))->>'status', 'rejected');
SELECT tt('the note is in the recent list',           sp_operator_report_list(:'k1')->'recent'->0->>'note', 'Amount received was KES 50');
SELECT t ('recent lists both decisions',              jsonb_array_length(sp_operator_report_list(:'k1')->'recent'), 2);
RESET ROLE;
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT tt('the owner sees the reason',                fn_report('year', NULL)->'purchase'->>'note', 'Amount received was KES 50');
RESET ROLE;

\echo ''
\echo '=== replacing the key ==='
SELECT sp_operator_set_key(:'k2');
SET LOCAL ROLE gt_app;
SELECT must_fail('the old key stops working',         format($$SELECT sp_operator_report_list(%L)$$, :'k1'), '42501');
SELECT t ('the new key works',                        jsonb_array_length(sp_operator_report_list(:'k2')->'recent'), 2);
RESET ROLE;
SELECT t ('still exactly one key row',                (SELECT count(*) FROM operator_secret)::int, 1);
SELECT t ('the second key is not in the audit log either', (SELECT count(*) FROM audit_log WHERE table_name = 'operator_secret' AND (before::text || after::text) ~* 'QQQQ')::int, 0);

\echo ''
\echo '=== nobody else gets any of this ==='
SELECT t ('owner role cannot list',                   has_function_privilege('gt_owner', 'sp_operator_report_list(text)', 'EXECUTE')::int, 0);
SELECT t ('owner role cannot decide',                 has_function_privilege('gt_owner', 'sp_operator_report_decide(text,uuid,boolean,text)', 'EXECUTE')::int, 0);
SELECT t ('attendant role cannot list',               has_function_privilege('gt_attendant', 'sp_operator_report_list(text)', 'EXECUTE')::int, 0);
SELECT t ('attendant role cannot decide',             has_function_privilege('gt_attendant', 'sp_operator_report_decide(text,uuid,boolean,text)', 'EXECUTE')::int, 0);
SELECT t ('the API role can list',                    has_function_privilege('gt_app', 'sp_operator_report_list(text)', 'EXECUTE')::int, 1);
SELECT t ('the API role can decide',                  has_function_privilege('gt_app', 'sp_operator_report_decide(text,uuid,boolean,text)', 'EXECUTE')::int, 1);
SELECT t ('the API role cannot set the key',          has_function_privilege('gt_app', 'sp_operator_set_key(text)', 'EXECUTE')::int, 0);
SELECT t ('the owner role cannot set the key',        has_function_privilege('gt_owner', 'sp_operator_set_key(text)', 'EXECUTE')::int, 0);
SELECT t ('the API role cannot test keys directly',   has_function_privilege('gt_app', 'fn_operator_ok(text)', 'EXECUTE')::int, 0);
SELECT t ('no app role can touch the key table',      (has_table_privilege('gt_app','operator_secret','SELECT') OR has_table_privilege('gt_owner','operator_secret','SELECT') OR has_table_privilege('gt_attendant','operator_secret','SELECT') OR has_table_privilege('gt_app','operator_secret','UPDATE') OR has_table_privilege('gt_owner','operator_secret','INSERT'))::int, 0);
SELECT set_config('app.staff_id', :'po', true);
SET LOCAL ROLE gt_owner;
SELECT must_fail('a shop owner cannot call the list, even with the key', format($$SELECT sp_operator_report_list(%L)$$, :'k2'), '42501');
SELECT must_fail('a shop owner cannot approve their own payment', format($$SELECT sp_operator_report_decide(%L, %L::uuid, true, NULL)$$, :'k2', :'pid2'), '42501');
SELECT must_fail('a shop owner cannot read the key table', $$SELECT * FROM operator_secret$$, '42501');
RESET ROLE;
SELECT set_config('app.staff_id', :'pa', true);
SET LOCAL ROLE gt_attendant;
SELECT must_fail('an attendant cannot call the list',  format($$SELECT sp_operator_report_list(%L)$$, :'k2'), '42501');
RESET ROLE;

DROP FUNCTION must_fail(text, text, text);
ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);
DROP FUNCTION IF EXISTS tt(text, text, text);

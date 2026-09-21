-- ============================================================================
-- GentsThriftKe — per-shop logo acceptance tests (psql only, rolled back at the end)
--
-- Self-contained. Run against a THROWAWAY database only:
--   psql "$ADMIN_DATABASE_URL" -f 99_test_logo.sql
-- ============================================================================

CREATE OR REPLACE FUNCTION t(label text, got numeric, want numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN got = want THEN 'PASS  ' ELSE 'FAIL  ' END
      || rpad(label, 58) || 'got ' || COALESCE(got::text,'null')
      || '  want ' || COALESCE(want::text,'null');
$$;

BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;

\set sr 'f2000001-0000-4000-8000-000000000001'
\set sv 'f2000002-0000-4000-8000-000000000002'
\set ro 'f3000001-0000-4000-8000-000000000001'
\set ra 'f3000002-0000-4000-8000-000000000002'
\set vo 'f3000003-0000-4000-8000-000000000003'
-- a real 1x1 PNG (70 bytes)
\set png 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='

-- psql variables are not substituted inside DO blocks, so pass the PNG as a setting
SELECT set_config('logo.png', :'png', false);

INSERT INTO shop (id, name) VALUES (:'sr', 'Logo Test Shop R'), (:'sv', 'Logo Test Shop V');
INSERT INTO staff (id, name, phone, role, pin_hash, shop_id) VALUES
  (:'ro', 'R Owner',     '254744000001', 'owner',     crypt('1234', gen_salt('bf')), :'sr'),
  (:'ra', 'R Attendant', '254744000002', 'attendant', crypt('5678', gen_salt('bf')), :'sr'),
  (:'vo', 'V Owner',     '254744000003', 'owner',     crypt('1234', gen_salt('bf')), :'sv');

\echo ''
\echo '=== shop logo ========================================================'
\echo '    --- before any upload ---'
SELECT t('no logo yet: fn_shop_has_logo is false',   fn_shop_has_logo(:'sr')::int, 0);
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;
SELECT t('owner reads "has_logo: false"',           ((fn_shop_logo()->>'has_logo') = 'false')::int, 1);

\echo '    --- owner sets a valid PNG ---'
SELECT t('setter reports 70 bytes',                 (sp_set_shop_logo('image/png', decode(current_setting('logo.png'),'base64'))->>'bytes')::numeric, 70);
SELECT t('owner can read it back as a data URI',    (fn_shop_logo()->>'data_uri' LIKE 'data:image/png;base64,iVBORw0KGgo%')::int, 1);
SELECT t('...with no line breaks in it',            (position(E'\n' in (fn_shop_logo()->>'data_uri')) = 0)::int, 1);
SELECT t('...and the base64 decodes to the same 70 bytes',
         octet_length(decode(split_part(fn_shop_logo()->>'data_uri', ',', 2), 'base64')), 70);
SELECT t('owner can read the table row (RLS, own shop)', (SELECT count(*) FROM shop_logo), 1);
DO $$ BEGIN
  UPDATE shop_logo SET content_type = 'image/png';
  RAISE NOTICE 'FAIL  owner updated shop_logo directly';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  owner cannot write shop_logo directly'; END $$;
DO $$ BEGIN
  DELETE FROM shop_logo;
  RAISE NOTICE 'FAIL  owner deleted shop_logo directly';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  owner cannot delete shop_logo directly'; END $$;
RESET ROLE;
SELECT t('fn_shop_has_logo is now true',            fn_shop_has_logo(:'sr')::int, 1);
SELECT t('a LOGO_SET audit row was written',        (SELECT count(*) FROM audit_log WHERE table_name = 'shop_logo' AND action = 'LOGO_SET' AND row_id = :'sr'), 1);
SELECT t('...that holds no image bytes',            (SELECT (COALESCE(before::text, '') || after::text NOT LIKE '%iVBORw0KGgo%' AND after::text LIKE '%sha256_16%')::int
                                                       FROM audit_log WHERE table_name = 'shop_logo' AND action = 'LOGO_SET' AND row_id = :'sr'), 1);

\echo '    --- the size and type rules ---'
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;
DO $$ BEGIN PERFORM sp_set_shop_logo('image/svg+xml', decode(current_setting('logo.png'),'base64'));
  RAISE NOTICE 'FAIL  SVG accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  SVG is refused'; END $$;
DO $$ BEGIN PERFORM sp_set_shop_logo('text/html', decode(current_setting('logo.png'),'base64'));
  RAISE NOTICE 'FAIL  text/html accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  text/html is refused'; END $$;
DO $$ BEGIN PERFORM sp_set_shop_logo(NULL, decode(current_setting('logo.png'),'base64'));
  RAISE NOTICE 'FAIL  NULL type accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a missing type is refused'; END $$;
DO $$ BEGIN PERFORM sp_set_shop_logo('image/png', '\xffd8ff' || decode(repeat('00', 60), 'hex'));
  RAISE NOTICE 'FAIL  PNG type with JPEG bytes accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a PNG type with JPEG bytes is refused'; END $$;
DO $$ BEGIN PERFORM sp_set_shop_logo('image/png', '\x89504e470d0a1a0a' || decode(repeat('00', 23), 'hex'));
  RAISE NOTICE 'FAIL  31 bytes accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  31 bytes is too small'; END $$;
DO $$ BEGIN PERFORM sp_set_shop_logo('image/png', '\x89504e470d0a1a0a' || decode(repeat('00', 262137), 'hex'));
  RAISE NOTICE 'FAIL  262145 bytes accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  262,145 bytes is too big'; END $$;
DO $$ BEGIN PERFORM sp_set_shop_logo('image/webp', '\x52494646' || decode('00000000', 'hex') || '\x57415645' || decode(repeat('00', 40), 'hex'));
  RAISE NOTICE 'FAIL  RIFF without WEBP accepted';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS  a RIFF file that is not WebP is refused'; END $$;
SELECT t('exactly 262,144 bytes is accepted',       (sp_set_shop_logo('image/png', '\x89504e470d0a1a0a' || decode(repeat('00', 262136), 'hex'))->>'bytes')::numeric, 262144);
SELECT t('a JPEG replaces it',                      (sp_set_shop_logo('image/jpeg', '\xffd8ffe0' || decode(repeat('00', 60), 'hex'))->>'bytes')::numeric, 64);
SELECT t('...and the type follows',                 ((fn_shop_logo()->>'content_type') = 'image/jpeg')::int, 1);
SELECT t('a WebP is accepted too',                  (sp_set_shop_logo('image/webp', '\x52494646' || decode('00000000', 'hex') || '\x57454250' || decode(repeat('00', 40), 'hex'))->>'bytes')::numeric, 52);
SELECT t('still exactly one row for the shop',      (SELECT count(*) FROM shop_logo), 1);
RESET ROLE;
SELECT t('every successful upload was audited (4 sets)', (SELECT count(*) FROM audit_log WHERE table_name = 'shop_logo' AND action = 'LOGO_SET' AND row_id = :'sr'), 4);
-- put the real PNG back for the remaining checks
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;
SELECT sp_set_shop_logo('image/png', decode(current_setting('logo.png'),'base64'));
RESET ROLE;

\echo '    --- the attendant may read the logo but never change or list it ---'
SELECT set_config('app.staff_id', :'ra', true);
SET LOCAL ROLE gt_attendant;
SELECT t('attendant reads the shop logo',           ((fn_shop_logo()->>'has_logo') = 'true')::int, 1);
SELECT t('...as a data URI',                        (fn_shop_logo()->>'data_uri' LIKE 'data:image/png;base64,%')::int, 1);
DO $$ BEGIN PERFORM sp_set_shop_logo('image/png', decode(current_setting('logo.png'),'base64'));
  RAISE NOTICE 'FAIL  attendant set the logo';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  an attendant cannot set the logo'; END $$;
DO $$ BEGIN PERFORM sp_remove_shop_logo();
  RAISE NOTICE 'FAIL  attendant removed the logo';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  an attendant cannot remove the logo'; END $$;
DO $$ BEGIN PERFORM 1 FROM shop_logo;
  RAISE NOTICE 'FAIL  attendant read the shop_logo table';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  an attendant cannot read the shop_logo table'; END $$;
RESET ROLE;
-- and even with the DEFINER functions reached by a non-owner session (grants widened by mistake)
SELECT set_config('app.staff_id', :'ra', true);
DO $$ BEGIN PERFORM sp_set_shop_logo('image/png', decode(current_setting('logo.png'),'base64'));
  RAISE NOTICE 'FAIL  attendant session set the logo as the DB owner';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  the function itself refuses a non-owner session'; END $$;
SELECT set_config('app.staff_id', '', true);
DO $$ BEGIN PERFORM sp_set_shop_logo('image/png', decode(current_setting('logo.png'),'base64'));
  RAISE NOTICE 'FAIL  no session set the logo';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS  and refuses a call with no session'; END $$;
SELECT t('no session reads "no logo"',              ((fn_shop_logo()->>'has_logo') = 'false')::int, 1);

\echo '    --- shop V cannot see or touch shop R''s logo ---'
SELECT set_config('app.staff_id', :'vo', true);
SET LOCAL ROLE gt_owner;
SELECT t('V sees no logo (R''s is not visible)',    ((fn_shop_logo()->>'has_logo') = 'false')::int, 1);
SELECT t('V sees no rows in shop_logo',             (SELECT count(*) FROM shop_logo), 0);
SELECT t('V removing a logo it does not have is harmless', ((sp_remove_shop_logo()->>'has_logo') = 'false')::int, 1);
SELECT t('V sets its own logo',                     (sp_set_shop_logo('image/jpeg', '\xffd8ffe0' || decode(repeat('00', 60), 'hex'))->>'bytes')::numeric, 64);
RESET ROLE;
SELECT t('R''s logo is untouched: still the PNG',   (SELECT (content_type = 'image/png' AND octet_length(data) = 70 AND updated_by = :'ro')::int FROM shop_logo WHERE shop_id = :'sr'), 1);
SELECT t('V''s row belongs to V',                   (SELECT (content_type = 'image/jpeg' AND updated_by = :'vo')::int FROM shop_logo WHERE shop_id = :'sv'), 1);
SELECT t('two shops, two logos',                    (SELECT count(*) FROM shop_logo), 2);

\echo '    --- removing ---'
SELECT set_config('app.staff_id', :'vo', true);
SET LOCAL ROLE gt_owner;
SELECT t('V removes its logo',                      ((sp_remove_shop_logo()->>'has_logo') = 'false')::int, 1);
RESET ROLE;
SELECT t('only V''s logo was deleted',              (SELECT count(*) FROM shop_logo WHERE shop_id = :'sr'), 1);
SELECT t('a LOGO_REMOVED audit row exists',         (SELECT count(*) FROM audit_log WHERE table_name = 'shop_logo' AND action = 'LOGO_REMOVED' AND row_id = :'sv'), 1);

\echo '    --- the report only says has_logo, never the bytes ---'
SELECT set_config('app.staff_id', :'ro', true);
SET LOCAL ROLE gt_owner;
SELECT t('report: has_logo is true for R',          ((fn_report('day', NULL)->'shop'->>'has_logo') = 'true')::int, 1);
SELECT t('report holds no image data',              (fn_report('day', NULL)::text NOT LIKE '%iVBORw0KGgo%' AND fn_report('day', NULL)::text NOT LIKE '%data:image%')::int, 1);
RESET ROLE;
SELECT set_config('app.staff_id', :'vo', true);
SET LOCAL ROLE gt_owner;
SELECT t('report: has_logo is false for V',         ((fn_report('day', NULL)->'shop'->>'has_logo') = 'false')::int, 1);
RESET ROLE;

ROLLBACK;
\echo ''
\echo 'Rolled back. The database is exactly as it was.'
\echo ''
DROP FUNCTION IF EXISTS t(text, numeric, numeric);

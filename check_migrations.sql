-- ============================================================================
-- Read-only: which numbered migration files does this database contain?
-- Every row is one file and one thing that only that file creates.
-- It only reads. Safe on any database, the live one included:
--   psql "$ADMIN_DATABASE_URL" -f check_migrations.sql
-- A database that is up to date through file 28 shows true on every row.
-- 04_seed.sql is data, so it cannot be checked.
-- `node migrate.mjs --baseline-through=N` runs this query and refuses unless the
-- rows are all true up to file N and all false after it.
-- ============================================================================

SELECT f.file, f.proof, COALESCE(f.present, false) AS present
FROM (VALUES
  ('01_schema.sql',  'table stock_movement',                         to_regclass('public.stock_movement') IS NOT NULL),
  ('02_logic.sql',   'function fn_on_hand',                          EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'fn_on_hand')),
  ('03_security.sql','role gt_owner',                                EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'gt_owner')),
  ('05_multi_tenant.sql','table shop',                               to_regclass('public.shop') IS NOT NULL),
  ('06_shop_scoped_views.sql','stock view filters by current_shop()', pg_get_viewdef(to_regclass('public.v_stock_on_hand')) LIKE '%current_shop%'),
  ('07_staff_manage.sql','policy owner_delete_attendant',            EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'owner_delete_attendant')),
  ('08_debug_reset_fix.sql','function fn_debug_reset_pin',           EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'fn_debug_reset_pin')),
  ('09_self_service_profile.sql','attendant may update own name',    EXISTS (SELECT 1 FROM information_schema.column_privileges WHERE grantee = 'gt_attendant' AND table_name = 'staff' AND column_name = 'name' AND privilege_type = 'UPDATE')),
  ('10_auth_return_phone.sql','login function returns phone',       (SELECT pg_get_function_result(oid) LIKE '%phone%' FROM pg_proc WHERE proname = 'fn_authenticate_staff')),
  ('11_shop_day.sql','shop.default_float',                          EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'shop' AND column_name = 'default_float')),
  ('12_shop_settings.sql','shop.timezone',                          EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'shop' AND column_name = 'timezone')),
  ('13_cash_out.sql','table cash_out',                              to_regclass('public.cash_out') IS NOT NULL),
  ('14_day_count.sql','table shop_day',                             to_regclass('public.shop_day') IS NOT NULL),
  ('15_reports.sql','index sale_shop_occurred_idx',                 to_regclass('public.sale_shop_occurred_idx') IS NOT NULL),
  ('16_shop_logo.sql','table shop_logo',                            to_regclass('public.shop_logo') IS NOT NULL),
  ('17_report_paywall.sql','table report_purchase',                 to_regclass('public.report_purchase') IS NOT NULL),
  ('18_operator_web.sql','table operator_secret',                   to_regclass('public.operator_secret') IS NOT NULL),
  ('19_sale_discount.sql','sale.discount',                          EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'sale' AND column_name = 'discount')),
  ('20_deactivation_takes_effect.sql','function current_staff_active', EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'current_staff_active')),
  ('21_writeoff_approval.sql','table writeoff_request',             to_regclass('public.writeoff_request') IS NOT NULL),
  ('22_sale_price_check.sql','sale reads the catalogue price',      (SELECT prosrc LIKE '%sell_price%' FROM pg_proc WHERE proname = 'sp_record_sale' AND pronargs = 10)),
  ('23_sale_date_bound.sql','sale has the live_call date bound',    (SELECT prosrc LIKE '%live_call%' FROM pg_proc WHERE proname = 'sp_record_sale' AND pronargs = 10)),
  ('24_statement_timeout.sql','statement_timeout on gt_app',        EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'gt_app' AND rolconfig::text LIKE '%statement_timeout%')),
  ('25_audit_log_tenant_scope.sql','audit_log.shop_id',             EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'audit_log' AND column_name = 'shop_id')),
  ('26_audit_log_remaining_writers.sql','settings function writes shop_id to audit', (SELECT prosrc ~ 'INSERT INTO audit_log[^;]*shop_id' FROM pg_proc WHERE proname = 'sp_update_shop_settings')),
  ('27_recurring_bills.sql','table bill_template',                  to_regclass('public.bill_template') IS NOT NULL),
  ('28_report_bills_by_name.sql','function fn_report_bills',        EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'fn_report_bills'))
) AS f(file, proof, present)
ORDER BY f.file;

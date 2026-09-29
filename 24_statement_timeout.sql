-- ============================================================================
-- GentsThriftKe -- close GT-SEC-011: a statement_timeout on every app-facing role.
--
-- No role had one set. A single slow or pathological query (a huge report date
-- range, a Neon-side hiccup, an adversarial input that makes a query plan go
-- bad) could hold a pooled connection open indefinitely. server.js's pool caps
-- at 10 connections (max: 10) -- a handful of stuck queries, accidental or
-- deliberate, exhausts it and the whole app stops answering for every shop
-- until someone kills the stuck queries by hand. Pure availability risk, not a
-- data/money integrity one, but cheap to close. See
-- security/reports/2026-09-28-audit.md (GT-SEC-011) for the full writeup.
--
-- 15s is comfortably above every legitimate query's measured p95 (catalogue
-- ~1.3s, dashboard ~2.7s under real network load against Neon -- the slowest
-- seen this audit), with wide headroom, while still killing anything actually
-- stuck long before it can exhaust the pool.
--
-- Confirmed safe for the offline-sync batch path specifically: /sync runs each
-- queued operation in its own transaction (server.js, the comment above the
-- /sync route), not the whole batch as one. statement_timeout bounds a single
-- statement's execution time, not a session's cumulative duration, so even a
-- 200-operation batch (which can take minutes of wall-clock time, almost
-- entirely network round-trip latency, not server-side execution) is
-- unaffected -- no individual statement in that path comes close to 15s.
--
-- gt_owner and gt_attendant get the same setting for defense in depth, in case
-- anyone ever connects directly with those credentials (e.g. via psql) rather
-- than only through the pooled gt_app connection. No app code change needed --
-- this takes effect at the role level, the moment a session (re)connects.
-- ============================================================================
BEGIN;

ALTER ROLE gt_app       SET statement_timeout = '15s';
ALTER ROLE gt_owner     SET statement_timeout = '15s';
ALTER ROLE gt_attendant SET statement_timeout = '15s';

COMMIT;

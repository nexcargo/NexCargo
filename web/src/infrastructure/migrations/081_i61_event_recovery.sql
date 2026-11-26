-- Migration 081 — I-6.1 R-2 Autonomous Event Recovery
-- Authority: Lead Architect implementation authorization for R-2 (event delivery reliability).
-- Purpose: Provides a bounded pass to claim undispatched events from the event_store
-- that have persisted but have failed or stalled consumer consumption. Integrates with
-- the MOD-016 delivery-processor endpoint and the pg_cron scheduled recovery.
--
-- PROBLEM (R-2):
-- Events that persist to analytics_schema.event_store (via migration 079's durable
-- append) may have FAILED or PROCESSING consumer states that prevent re-dispatch.
-- Without a dedicated claim function, these events remain stranded indefinitely,
-- and the only recovery path requires manual intervention or a pg_cron job that
-- invokes the TypeScript replayFailedConsumptions path indirectly.
--
-- CORRECTION (minimum safe, reuse existing architecture):
-- 1. Add a SECURITY DEFINER function that atomically claims events from
--    analytics_schema.event_consumer_state with FAILED status and attempts < max,
--    OR PROCESSING status stalled beyond the timeout, returning their envelopes
--    from analytics_schema.event_store so the TypeScript consumer can re-execute.
-- 2. The function mirrors the selection logic of claim_failed_event_consumptions
--    from migration 060 but is purpose-built for the delivery-processor's recovery
--    pass, and does not modify consumer state beyond what's needed.
-- 3. Rows at the attempt ceiling are left FAILED for operator inspection per
--    ESS-001C bounded retry discipline; no infinite retry loop is established.
-- 4. Returns full event envelope data (matching the type expected by the
--    delivery-processor's processor.replayFailedEventConsumptions integration).
-- Deliberately NOT done: new tables, new queues, new cron jobs, new event types.
--
-- ROLLBACK (forward-only file; run manually only with LA authorization):
--   DROP FUNCTION IF EXISTS public.claim_undispatched_event_consumptions(...);
--   DELETE FROM supabase_migrations.schema_migrations WHERE version = '20261126150000';
-- ============================================================================

-- Confirm pre-state: required objects exist (fail loudly on missing dependency)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_namespace WHERE nspname = 'analytics_schema'
  ) THEN
    RAISE EXCEPTION '081 pre-state: analytics_schema missing (migration 059/060 not applied)';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'analytics_schema' AND table_name = 'event_store'
  ) THEN
    RAISE EXCEPTION '081 pre-state: analytics_schema.event_store missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'analytics_schema' AND table_name = 'event_consumer_state'
  ) THEN
    RAISE EXCEPTION '081 pre-state: analytics_schema.event_consumer_state missing';
  END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- Part 1 — SECDEF function: claim_undispatched_event_consumptions
-- ----------------------------------------------------------------------------
-- Claims FAILED/stalled consumer states atomically and returns the event envelope
-- from event_store so the TypeScript consumer can re-execute handlers.
-- Selection criteria (mirroring claim_failed_event_consumptions but purpose-built
-- for the delivery-processor recovery pass):
--   • status = 'FAILED' AND attempts < p_max_attempts
--   • status = 'PROCESSING' AND last_attempt_at is older than stall timeout
--   Rows at the attempt ceiling are left FAILED for operator inspection.
-- COMPLETED rows are never returned. Result includes the full event envelope
-- payload, classification, criticality, and correlation/causation IDs.
CREATE OR REPLACE FUNCTION public.claim_undispatched_event_consumptions(
  p_consumer_name VARCHAR(100) DEFAULT NULL,
  p_max_attempts INTEGER DEFAULT 5,
  p_batch_size INTEGER DEFAULT 25,
  p_stall_timeout_seconds INTEGER DEFAULT 300
)
RETURNS TABLE (
  event_id UUID,
  consumer_name VARCHAR(100),
  attempts INTEGER,
  event_type VARCHAR(255),
  event_timestamp TIMESTAMPTZ,
  source_module VARCHAR(50),
  aggregate_id TEXT,
  aggregate_type VARCHAR(100),
  payload JSONB,
  correlation_id TEXT,
  causation_id TEXT,
  version INTEGER,
  classification VARCHAR(50),
  criticality VARCHAR(50)
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_batch INTEGER;
  v_max INTEGER;
  v_stall INTEGER;
BEGIN
  v_batch := LEAST(GREATEST(COALESCE(p_batch_size, 25), 1), 100);
  v_max   := LEAST(GREATEST(COALESCE(p_max_attempts, 5), 1), 10);
  v_stall := GREATEST(COALESCE(p_stall_timeout_seconds, 300), 1);

  RETURN QUERY
  WITH candidate AS (
    SELECT s.event_id AS c_eid, s.consumer_name AS c_cname, s.attempts AS c_attempts
    FROM analytics_schema.event_consumer_state s
    WHERE (
      (s.status = 'FAILED' AND s.attempts < v_max)
      OR (
        s.status = 'PROCESSING'
        AND s.last_attempt_at < now() - make_interval(secs => v_stall)
      )
    )
    AND (p_consumer_name IS NULL OR s.consumer_name = p_consumer_name)
    ORDER BY s.last_attempt_at NULLS FIRST, s.first_seen_at
    LIMIT v_batch
    FOR UPDATE SKIP LOCKED
  ), claimed AS (
    UPDATE analytics_schema.event_consumer_state s
    SET status = 'PROCESSING', last_attempt_at = now()
    FROM candidate c
    WHERE s.event_id = c.c_eid AND s.consumer_name = c.c_cname
    RETURNING s.event_id, s.consumer_name, s.attempts
  )
  SELECT
    cl.event_id,
    cl.consumer_name,
    cl.attempts,
    e.event_type,
    e."timestamp",
    e.source_module,
    COALESCE(e.aggregate_ref, e.aggregate_id::TEXT),
    e.aggregate_type,
    e.payload,
    COALESCE(e.correlation_ref, e.correlation_id::TEXT),
    e.causation_id::TEXT,
    COALESCE(e.version, 1),
    e.classification,
    e.criticality
  FROM claimed cl
  JOIN analytics_schema.event_store e ON e.event_id = cl.event_id;
END;
$$;

COMMENT ON FUNCTION public.claim_undispatched_event_consumptions(VARCHAR, INTEGER, INTEGER, INTEGER) IS
  'I-6.1 R-2: atomic claim of undispatched event consumptions for delivery-processor recovery pass.
   Returns full event envelope from event_store so TypeScript consumer can re-execute handlers.
   Bounded by ESS-001C §4.1; rows at attempt ceiling left FAILED for operator inspection.
   Idempotent: concurrent calls cannot dispatch same event twice due to FOR UPDATE SKIP LOCKED.';

-- ----------------------------------------------------------------------------
-- Part 2 — Privileges: service_role only, no client reach
-- ----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.claim_undispatched_event_consumptions(VARCHAR, INTEGER, INTEGER, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_undispatched_event_consumptions(VARCHAR, INTEGER, INTEGER, INTEGER) FROM authenticated, anon;
GRANT EXECUTE ON FUNCTION public.claim_undispatched_event_consumptions(VARCHAR, INTEGER, INTEGER, INTEGER) TO service_role;

-- The delivery-processor reads stored envelopes; service_role also needs SELECT
-- on event_store and event_consumer_state for diagnostics and recovery.
GRANT USAGE ON SCHEMA analytics_schema TO service_role;
GRANT SELECT ON analytics_schema.event_store TO service_role;
GRANT SELECT ON analytics_schema.event_consumer_state TO service_role;

-- ----------------------------------------------------------------------------
-- Part 3 — Post-state assertions
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_cfg TEXT;
BEGIN
  IF NOT has_function_privilege('service_role', 'public.claim_undispatched_event_consumptions(varchar,integer,integer,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION '081 post-state: service_role cannot execute claim_undispatched_event_consumptions';
  END IF;
  IF has_function_privilege('authenticated', 'public.claim_undispatched_event_consumptions(varchar,integer,integer,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION '081 post-state: authenticated must not execute claim_undispatched_event_consumptions';
  END IF;
  IF has_function_privilege('anon', 'public.claim_undispatched_event_consumptions(varchar,integer,integer,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION '081 post-state: anon must not execute claim_undispatched_event_consumptions';
  END IF;

  -- 056 exposure must be byte-identical; this migration must not widen it.
  SELECT COALESCE(string_agg(setting, ','), '') INTO v_cfg
  FROM (
    SELECT unnest(string_to_array(regexp_replace(
      COALESCE((SELECT setting FROM pg_settings WHERE name = 'pgrst.db_schemas'), ''),
      '\s+', '', 'g'), ',')) AS setting
  ) s;
  IF v_cfg IS NULL OR position('analytics_schema' in v_cfg) > 0 THEN
    RAISE EXCEPTION '081 post-state: analytics_schema must remain unexposed (056 boundary)';
  END IF;
END;
$$;
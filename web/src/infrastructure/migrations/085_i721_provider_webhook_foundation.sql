-- ============================================================================
-- NexCargo Migration 085 — I-7.2.1 Provider Integration Foundation
--
-- Authority: LA authorization for I-7.2.1 (payment integration foundation).
-- Trusted baseline: b4a0919d2088221ee52b8493c4a116472019b374
-- Target: development Supabase project only (cvdggspiudmudbbdkjrc).
--
-- PURPOSE
--   Provide a durable, provider-neutral store for INBOUND payment-provider
--   webhook events so that delivery, deduplication, retry and crash recovery
--   do not depend on process memory. This is transport/event bookkeeping only:
--   it never confirms a payment. public.confirm_payment_via_webhook() remains
--   the sole payment-confirmation authority.
--
--   Three SECURITY DEFINER functions are added:
--     * ingest_provider_webhook_event(...)  -> durable, unique registration
--     * claim_provider_webhook_event(...)   -> atomic worker claim (SKIP LOCKED)
--     * complete_provider_webhook_event(...)-> terminal/retry transition
--
--   They are service_role-only. No table privileges are granted to anon,
--   authenticated or service_role; all access goes through the SECDEF functions.
--
-- WHY A DEDICATED TABLE (not analytics_schema.event_store)
--   analytics_schema.event_store/event_consumer_state model OUTBOUND domain
--   events and per-consumer delivery state. This increment models INBOUND
--   provider transport events identified by (provider, provider_event_id),
--   with worker-claim/stall semantics. Reusing the outbound store would
--   conflate two different lifecycles. The claim pattern (status + attempts +
--   FOR UPDATE SKIP LOCKED + stall timeout) is deliberately reused.
--
-- NON-GOALS / NON-NEGOTIABLE PROTECTIONS
--   * Does NOT redefine execute_settlement, approve_settlement,
--     create_settlement_request or any other I-6 function.
--   * Does NOT redefine initiate_payment_intent, confirm_payment_via_webhook,
--     get_escrow_with_details or update_platform_fee_config (I-7.1).
--   * Does NOT touch escrow/payment/ledger tables, RLS policies, or triggers.
--   * Stores NO secrets, auth headers, phone numbers or card data. The caller
--     supplies an already-sanitised JSON payload and the function caps its size.
--   * No provider-specific assumptions: provider is an opaque string.
--
-- ROLLBACK (forward-only file; run only with LA authorization):
--   DROP FUNCTION IF EXISTS public.complete_provider_webhook_event(uuid, varchar, varchar, text, timestamptz);
--   DROP FUNCTION IF EXISTS public.claim_provider_webhook_event(varchar, uuid, integer);
--   DROP FUNCTION IF EXISTS public.ingest_provider_webhook_event(varchar, varchar, varchar, varchar, jsonb, uuid);
--   DROP TABLE IF EXISTS financial_schema.provider_webhook_events;
--   DELETE FROM supabase_migrations.schema_migrations WHERE name = '085_i721_provider_webhook_foundation';
-- ============================================================================

-- ============================================================================
-- SECTION 0: Pre-state assertions
-- ============================================================================
DO $i721_pre$
BEGIN
  IF to_regclass('financial_schema.payment_intents') IS NULL
     OR to_regclass('financial_schema.escrow_records') IS NULL
     OR to_regclass('financial_schema.financial_ledger_entries') IS NULL THEN
    RAISE EXCEPTION '085 PRE: a required financial_schema table is absent';
  END IF;
  IF to_regprocedure('public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)') IS NULL THEN
    RAISE EXCEPTION '085 PRE: I-7.1 confirm_payment_via_webhook is absent';
  END IF;
  IF to_regclass('financial_schema.provider_webhook_events') IS NOT NULL THEN
    RAISE EXCEPTION '085 PRE: provider_webhook_events already exists; this migration is forward-only';
  END IF;
END
$i721_pre$;

-- ============================================================================
-- SECTION 1: Durable inbound provider webhook event store
-- ============================================================================
CREATE TABLE financial_schema.provider_webhook_events (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    provider            VARCHAR(50)  NOT NULL,
    provider_event_id   VARCHAR(255) NOT NULL,
    provider_reference  VARCHAR(255),
    event_type          VARCHAR(100) NOT NULL,
    payload             JSONB        NOT NULL DEFAULT '{}'::jsonb,
    status              VARCHAR(20)  NOT NULL DEFAULT 'RECEIVED',
    attempts            INTEGER      NOT NULL DEFAULT 0,
    max_attempts        INTEGER      NOT NULL DEFAULT 5,
    last_error          TEXT,
    claimed_by          VARCHAR(100),
    claimed_at          TIMESTAMPTZ,
    next_attempt_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    processed_at        TIMESTAMPTZ,
    correlation_id      UUID,
    created_at          TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at          TIMESTAMPTZ  NOT NULL DEFAULT now(),
    version             INTEGER      NOT NULL DEFAULT 1,
    CONSTRAINT provider_webhook_events_provider_event_key
        UNIQUE (provider, provider_event_id),
    CONSTRAINT provider_webhook_events_provider_check
        CHECK (btrim(provider) <> ''),
    CONSTRAINT provider_webhook_events_event_id_check
        CHECK (btrim(provider_event_id) <> ''),
    CONSTRAINT provider_webhook_events_event_type_check
        CHECK (btrim(event_type) <> ''),
    CONSTRAINT provider_webhook_events_status_check
        CHECK (status IN ('RECEIVED', 'PROCESSING', 'PROCESSED', 'FAILED', 'IGNORED')),
    CONSTRAINT provider_webhook_events_attempts_check
        CHECK (attempts >= 0),
    CONSTRAINT provider_webhook_events_max_attempts_check
        CHECK (max_attempts BETWEEN 1 AND 20),
    CONSTRAINT provider_webhook_events_payload_size_check
        CHECK (octet_length(payload::text) <= 16384)
);

COMMENT ON TABLE financial_schema.provider_webhook_events IS
  'I-7.2.1: durable inbound provider webhook events. Deduplicated by
   (provider, provider_event_id), claimed atomically by a worker, retried with
   bounded attempts and reclaimed after a stall timeout. Never confirms payments.';

CREATE INDEX idx_provider_webhook_events_claimable
    ON financial_schema.provider_webhook_events (status, next_attempt_at)
    WHERE status IN ('RECEIVED', 'FAILED');

CREATE INDEX idx_provider_webhook_events_processing
    ON financial_schema.provider_webhook_events (claimed_at)
    WHERE status = 'PROCESSING';

CREATE INDEX idx_provider_webhook_events_reference
    ON financial_schema.provider_webhook_events (provider, provider_reference);

-- Deny direct client access entirely. RLS is enabled with no policies so that
-- even a future accidental grant cannot expose rows to anon/authenticated.
ALTER TABLE financial_schema.provider_webhook_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE financial_schema.provider_webhook_events FROM PUBLIC;
REVOKE ALL ON TABLE financial_schema.provider_webhook_events FROM anon;
REVOKE ALL ON TABLE financial_schema.provider_webhook_events FROM authenticated;
REVOKE ALL ON TABLE financial_schema.provider_webhook_events FROM service_role;

-- ============================================================================
-- SECTION 2: SECDEF FUNCTION — ingest_provider_webhook_event()
-- ============================================================================
-- Registers an inbound event once. Duplicate deliveries return the existing
-- row status so the caller can short-circuit an already-processed event.
-- The payload is already sanitised by the caller; this function caps its size.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ingest_provider_webhook_event(
    p_provider            VARCHAR,
    p_provider_event_id   VARCHAR,
    p_event_type          VARCHAR,
    p_provider_reference  VARCHAR DEFAULT NULL,
    p_payload             JSONB   DEFAULT '{}'::jsonb,
    p_correlation_id      UUID    DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    v_provider   VARCHAR(50);
    v_event_id   VARCHAR(255);
    v_event_type VARCHAR(100);
    v_reference  VARCHAR(255);
    v_payload    JSONB;
    v_id         UUID;
    v_status     VARCHAR(20);
    v_processed  TIMESTAMPTZ;
BEGIN
    IF auth.role() IS DISTINCT FROM 'service_role' THEN
        RAISE EXCEPTION 'ACCESS_DENIED: ingest_provider_webhook_event requires service_role';
    END IF;

    v_provider := lower(btrim(COALESCE(p_provider, '')));
    v_event_id := btrim(COALESCE(p_provider_event_id, ''));
    v_event_type := btrim(COALESCE(p_event_type, ''));
    v_reference := NULLIF(btrim(COALESCE(p_provider_reference, '')), '');
    v_payload := COALESCE(p_payload, '{}'::jsonb);

    IF v_provider = '' OR length(v_provider) > 50 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER: provider must be 1..50 characters';
    END IF;
    IF v_event_id = '' OR length(v_event_id) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_EVENT_ID: provider event id must be 1..255 characters';
    END IF;
    IF v_event_type = '' OR length(v_event_type) > 100 THEN
        RAISE EXCEPTION 'INVALID_EVENT_TYPE: event type must be 1..100 characters';
    END IF;
    IF v_reference IS NOT NULL AND length(v_reference) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_REFERENCE: provider reference exceeds 255 characters';
    END IF;
    IF octet_length(v_payload::text) > 16384 THEN
        RAISE EXCEPTION 'PAYLOAD_TOO_LARGE: sanitised payload exceeds 16 KiB';
    END IF;

    INSERT INTO financial_schema.provider_webhook_events (
        provider, provider_event_id, provider_reference, event_type,
        payload, status, correlation_id
    ) VALUES (
        v_provider, v_event_id, v_reference, v_event_type,
        v_payload, 'RECEIVED', p_correlation_id
    )
    ON CONFLICT (provider, provider_event_id) DO NOTHING
    RETURNING id, status INTO v_id, v_status;

    IF v_id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'accepted',
            'event_id', v_id,
            'status', v_status
        );
    END IF;

    SELECT id, status, processed_at
    INTO v_id, v_status, v_processed
    FROM financial_schema.provider_webhook_events
    WHERE provider = v_provider AND provider_event_id = v_event_id;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'duplicate',
        'event_id', v_id,
        'status', v_status,
        'processed_at', v_processed
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.ingest_provider_webhook_event(VARCHAR, VARCHAR, VARCHAR, VARCHAR, JSONB, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.ingest_provider_webhook_event(VARCHAR, VARCHAR, VARCHAR, VARCHAR, JSONB, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.ingest_provider_webhook_event(VARCHAR, VARCHAR, VARCHAR, VARCHAR, JSONB, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.ingest_provider_webhook_event(VARCHAR, VARCHAR, VARCHAR, VARCHAR, JSONB, UUID) TO service_role;

COMMENT ON FUNCTION public.ingest_provider_webhook_event(VARCHAR, VARCHAR, VARCHAR, VARCHAR, JSONB, UUID) IS
  'I-7.2.1: registers an inbound provider webhook event exactly once by
   (provider, provider_event_id). Returns accepted/duplicate with current status.
   Service-role only. Does not confirm payments.';

-- ============================================================================
-- SECTION 3: SECDEF FUNCTION — claim_provider_webhook_event()
-- ============================================================================
-- Atomically claims one eligible event for a worker. Eligibility:
--   * RECEIVED/FAILED with next_attempt_at <= now() and attempts < max_attempts
--   * PROCESSING whose claim is older than the stall timeout (crash recovery)
-- FOR UPDATE SKIP LOCKED guarantees two workers cannot receive the same row.
-- When p_event_id is supplied, only that event may be claimed.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_provider_webhook_event(
    p_worker_id              VARCHAR,
    p_event_id               UUID DEFAULT NULL,
    p_stall_timeout_seconds  INTEGER DEFAULT 300
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    v_worker VARCHAR(100);
    v_stall  INTEGER;
    v_row    financial_schema.provider_webhook_events%ROWTYPE;
BEGIN
    IF auth.role() IS DISTINCT FROM 'service_role' THEN
        RAISE EXCEPTION 'ACCESS_DENIED: claim_provider_webhook_event requires service_role';
    END IF;

    v_worker := btrim(COALESCE(p_worker_id, ''));
    IF v_worker = '' OR length(v_worker) > 100 THEN
        RAISE EXCEPTION 'INVALID_WORKER_ID: worker id must be 1..100 characters';
    END IF;
    v_stall := GREATEST(COALESCE(p_stall_timeout_seconds, 300), 1);

    WITH candidate AS (
        SELECT e.id
        FROM financial_schema.provider_webhook_events e
        WHERE (p_event_id IS NULL OR e.id = p_event_id)
          AND (
                (e.status IN ('RECEIVED', 'FAILED')
                 AND e.next_attempt_at <= now()
                 AND e.attempts < e.max_attempts)
             OR (e.status = 'PROCESSING'
                 AND e.claimed_at IS NOT NULL
                 AND e.claimed_at < now() - make_interval(secs => v_stall)
                 AND e.attempts < e.max_attempts)
          )
        ORDER BY e.next_attempt_at ASC, e.created_at ASC
        LIMIT 1
        FOR UPDATE SKIP LOCKED
    ), claimed AS (
        UPDATE financial_schema.provider_webhook_events e
        SET status         = 'PROCESSING',
            attempts       = e.attempts + 1,
            claimed_by     = v_worker,
            claimed_at     = now(),
            updated_at     = now(),
            version        = e.version + 1
        FROM candidate c
        WHERE e.id = c.id
        RETURNING e.*
    )
    SELECT * INTO v_row FROM claimed;

    IF v_row.id IS NULL THEN
        RETURN jsonb_build_object('success', true, 'action', 'no_event');
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'claimed',
        'event_id', v_row.id,
        'provider', v_row.provider,
        'provider_event_id', v_row.provider_event_id,
        'provider_reference', v_row.provider_reference,
        'event_type', v_row.event_type,
        'payload', v_row.payload,
        'attempts', v_row.attempts,
        'correlation_id', v_row.correlation_id
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.claim_provider_webhook_event(VARCHAR, UUID, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_provider_webhook_event(VARCHAR, UUID, INTEGER) FROM anon;
REVOKE ALL ON FUNCTION public.claim_provider_webhook_event(VARCHAR, UUID, INTEGER) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.claim_provider_webhook_event(VARCHAR, UUID, INTEGER) TO service_role;

COMMENT ON FUNCTION public.claim_provider_webhook_event(VARCHAR, UUID, INTEGER) IS
  'I-7.2.1: atomically claims one eligible inbound provider webhook event for a
   worker using FOR UPDATE SKIP LOCKED. Reclaims stalled PROCESSING rows after
   the timeout. Service-role only. Does not confirm payments.';

-- ============================================================================
-- SECTION 4: SECDEF FUNCTION — complete_provider_webhook_event()
-- ============================================================================
-- Transitions a claimed event to PROCESSED/IGNORED (terminal) or FAILED
-- (retryable, with next_attempt_at). Requires the current claim holder so a
-- stale worker cannot overwrite a row reclaimed by another worker.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.complete_provider_webhook_event(
    p_event_id         UUID,
    p_worker_id        VARCHAR,
    p_status           VARCHAR,
    p_last_error       TEXT DEFAULT NULL,
    p_next_attempt_at  TIMESTAMPTZ DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    v_worker VARCHAR(100);
    v_status VARCHAR(20);
    v_row    financial_schema.provider_webhook_events%ROWTYPE;
    v_next   TIMESTAMPTZ;
BEGIN
    IF auth.role() IS DISTINCT FROM 'service_role' THEN
        RAISE EXCEPTION 'ACCESS_DENIED: complete_provider_webhook_event requires service_role';
    END IF;

    v_worker := btrim(COALESCE(p_worker_id, ''));
    IF v_worker = '' OR length(v_worker) > 100 THEN
        RAISE EXCEPTION 'INVALID_WORKER_ID: worker id must be 1..100 characters';
    END IF;

    v_status := upper(btrim(COALESCE(p_status, '')));
    IF v_status NOT IN ('PROCESSED', 'FAILED', 'IGNORED') THEN
        RAISE EXCEPTION 'INVALID_EVENT_STATUS: % is not a terminal or retryable outcome', p_status;
    END IF;

    SELECT * INTO v_row
    FROM financial_schema.provider_webhook_events
    WHERE id = p_event_id
    FOR UPDATE;

    IF v_row.id IS NULL THEN
        RAISE EXCEPTION 'WEBHOOK_EVENT_NOT_FOUND: event % not found', p_event_id;
    END IF;
    IF v_row.status <> 'PROCESSING' THEN
        RAISE EXCEPTION 'WEBHOOK_EVENT_NOT_CLAIMED: event % is in status %', p_event_id, v_row.status;
    END IF;
    IF v_row.claimed_by IS DISTINCT FROM v_worker THEN
        RAISE EXCEPTION 'WEBHOOK_EVENT_CLAIM_MISMATCH: event % is claimed by another worker', p_event_id;
    END IF;

    IF v_status = 'FAILED' THEN
        v_next := COALESCE(p_next_attempt_at, now() + interval '60 seconds');
        UPDATE financial_schema.provider_webhook_events
        SET status          = 'FAILED',
            last_error      = left(p_last_error, 500),
            next_attempt_at = v_next,
            claimed_by      = NULL,
            claimed_at      = NULL,
            updated_at      = now(),
            version         = version + 1
        WHERE id = p_event_id;
    ELSE
        UPDATE financial_schema.provider_webhook_events
        SET status          = v_status,
            last_error      = CASE WHEN v_status = 'IGNORED' THEN left(p_last_error, 500) ELSE NULL END,
            processed_at    = now(),
            next_attempt_at = now(),
            claimed_by      = NULL,
            claimed_at      = NULL,
            updated_at      = now(),
            version         = version + 1
        WHERE id = p_event_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'completed',
        'event_id', p_event_id,
        'status', v_status
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.complete_provider_webhook_event(UUID, VARCHAR, VARCHAR, TEXT, TIMESTAMPTZ) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.complete_provider_webhook_event(UUID, VARCHAR, VARCHAR, TEXT, TIMESTAMPTZ) FROM anon;
REVOKE ALL ON FUNCTION public.complete_provider_webhook_event(UUID, VARCHAR, VARCHAR, TEXT, TIMESTAMPTZ) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.complete_provider_webhook_event(UUID, VARCHAR, VARCHAR, TEXT, TIMESTAMPTZ) TO service_role;

COMMENT ON FUNCTION public.complete_provider_webhook_event(UUID, VARCHAR, VARCHAR, TEXT, TIMESTAMPTZ) IS
  'I-7.2.1: records the outcome of a claimed inbound provider webhook event.
   PROCESSED/IGNORED are terminal; FAILED schedules a bounded retry. The current
   claim holder must match. Service-role only. Does not confirm payments.';

-- ============================================================================
-- SECTION 5: Post-state assertions
-- ============================================================================
DO $i721_post$
DECLARE
    v_def TEXT;
    v_policy_count INTEGER;
BEGIN
    -- 5.1 Table, RLS, uniqueness and index presence.
    IF to_regclass('financial_schema.provider_webhook_events') IS NULL THEN
        RAISE EXCEPTION '085 POST: provider_webhook_events is absent';
    END IF;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.provider_webhook_events'::regclass) THEN
        RAISE EXCEPTION '085 POST: RLS is not enabled on provider_webhook_events';
    END IF;
    SELECT COUNT(*) INTO v_policy_count FROM pg_policy
    WHERE polrelid = 'financial_schema.provider_webhook_events'::regclass;
    IF v_policy_count <> 0 THEN
        RAISE EXCEPTION '085 POST: provider_webhook_events must have no RLS policies';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'financial_schema.provider_webhook_events'::regclass
          AND conname = 'provider_webhook_events_provider_event_key'
          AND contype = 'u'
    ) THEN
        RAISE EXCEPTION '085 POST: the (provider, provider_event_id) uniqueness constraint is absent';
    END IF;

    -- 5.2 No direct table access for client roles (nor service_role).
    IF has_table_privilege('anon', 'financial_schema.provider_webhook_events', 'SELECT')
       OR has_table_privilege('authenticated', 'financial_schema.provider_webhook_events', 'SELECT')
       OR has_table_privilege('anon', 'financial_schema.provider_webhook_events', 'INSERT')
       OR has_table_privilege('authenticated', 'financial_schema.provider_webhook_events', 'INSERT') THEN
        RAISE EXCEPTION '085 POST: provider_webhook_events is readable/writable by a client role';
    END IF;

    -- 5.3 New functions are SECDEF with a pinned search_path.
    IF EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public'
          AND p.proname IN ('ingest_provider_webhook_event','claim_provider_webhook_event','complete_provider_webhook_event')
          AND (NOT p.prosecdef OR NOT (p.proconfig @> ARRAY['search_path=pg_catalog, pg_temp']))
    ) THEN
        RAISE EXCEPTION '085 POST: a provider webhook function is not SECDEF with the pinned search_path';
    END IF;

    -- 5.4 Function grants are service_role only.
    IF has_function_privilege('anon','public.ingest_provider_webhook_event(varchar,varchar,varchar,varchar,jsonb,uuid)','EXECUTE')
       OR has_function_privilege('authenticated','public.ingest_provider_webhook_event(varchar,varchar,varchar,varchar,jsonb,uuid)','EXECUTE')
       OR NOT has_function_privilege('service_role','public.ingest_provider_webhook_event(varchar,varchar,varchar,varchar,jsonb,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '085 POST: ingest_provider_webhook_event grants are not the intended set';
    END IF;
    IF has_function_privilege('anon','public.claim_provider_webhook_event(varchar,uuid,integer)','EXECUTE')
       OR has_function_privilege('authenticated','public.claim_provider_webhook_event(varchar,uuid,integer)','EXECUTE')
       OR NOT has_function_privilege('service_role','public.claim_provider_webhook_event(varchar,uuid,integer)','EXECUTE') THEN
        RAISE EXCEPTION '085 POST: claim_provider_webhook_event grants are not the intended set';
    END IF;
    IF has_function_privilege('anon','public.complete_provider_webhook_event(uuid,varchar,varchar,text,timestamptz)','EXECUTE')
       OR has_function_privilege('authenticated','public.complete_provider_webhook_event(uuid,varchar,varchar,text,timestamptz)','EXECUTE')
       OR NOT has_function_privilege('service_role','public.complete_provider_webhook_event(uuid,varchar,varchar,text,timestamptz)','EXECUTE') THEN
        RAISE EXCEPTION '085 POST: complete_provider_webhook_event grants are not the intended set';
    END IF;

    -- 5.5 I-7.1 confirmation remains service_role-only and untouched.
    IF has_function_privilege('anon','public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)','EXECUTE')
       OR has_function_privilege('authenticated','public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)','EXECUTE')
       OR NOT has_function_privilege('service_role','public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '085 POST: confirm_payment_via_webhook grants changed';
    END IF;

    -- 5.6 I-6 settlement controls remain intact.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'execute_settlement';
    IF v_def IS NULL
       OR position('CONTRACT_NOT_COMPLETED' in v_def) = 0
       OR position('RELEASE_ELIGIBLE' in v_def) = 0
       OR position('''ADMIN'', ''SUPER_ADMIN'', ''MODERATOR''' in v_def) > 0 THEN
        RAISE EXCEPTION '085 POST: execute_settlement controls changed';
    END IF;

    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'approve_settlement';
    IF v_def IS NULL OR position('v_user_role <> ''SUPER_ADMIN''' in v_def) = 0 THEN
        RAISE EXCEPTION '085 POST: approve_settlement authority changed';
    END IF;

    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'create_settlement_request';
    IF v_def IS NULL OR position('CONTRACT_NOT_COMPLETED' in v_def) = 0 THEN
        RAISE EXCEPTION '085 POST: create_settlement_request contract gate changed';
    END IF;

    -- 5.7 Existing financial RLS remains enabled.
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.payment_intents'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.escrow_records'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.financial_ledger_entries'::regclass) THEN
        RAISE EXCEPTION '085 POST: existing financial RLS is not enabled';
    END IF;
END
$i721_post$;

-- ============================================================================
-- NexCargo Migration 094 - I-7 Workstream 1 Financial Integrity Repair
--
-- Authority: LA authorization for I-7 Workstream 1 (financial integrity,
--            reproducibility and recovery). Development project only.
--
-- PURPOSE
--   Forward-only repair/additive migration that:
--     1. Re-establishes the intended refund execution definitions and bounds
--        refund retries (the canonical 091-093 sources are corrected separately
--        so a clean build reproduces the same end state).
--     2. Makes refund finality semantics explicit: external confirmation is not
--        accounting completion. Confirmation still writes no ledger entry.
--     3. Returns an explicitly failed refund to AUTHORIZED instead of stranding
--        it in AWAITING_EXTERNAL_CONFIRMATION, and adds a bounded, service-role
--        recovery RPC to re-arm a failed instruction.
--     4. Adds a bounded, SUPER_ADMIN-gated recovery path for a settlement whose
--        provider explicitly reported failure (re-enters the normal approval
--        workflow; it never moves funds itself).
--     5. Adds a callable stale-webhook recovery RPC and reports events that
--        exhausted retries for manual review instead of silently failing them.
--     6. Removes direct DML privileges that bypass the authoritative RPCs.
--
-- NON-GOALS
--   No refund ledger/accounting policy is invented. Refund accounting remains
--   PENDING LA decision. No provider is activated. No protected I-6/I-7
--   function is redefined; their pinned hashes are re-verified below.
--
-- ROLLBACK (forward-only, only with LA authorization): restore the 093 version
-- of confirm_refund_via_webhook and 091 version of prepare_refund_instruction;
-- drop recover_refund_instruction, recover_failed_settlement_instruction and
-- recover_provider_webhook_events; re-grant the revoked DML privileges.
-- ============================================================================

DO $i7ws1_pre$
BEGIN
    IF to_regclass('financial_schema.refund_instructions') IS NULL THEN
        RAISE EXCEPTION '094 PRE: financial_schema.refund_instructions is absent';
    END IF;
    IF to_regclass('financial_schema.refund_outbound_instructions') IS NULL THEN
        RAISE EXCEPTION '094 PRE: financial_schema.refund_outbound_instructions is absent';
    END IF;
    IF to_regclass('financial_schema.settlement_requests') IS NULL THEN
        RAISE EXCEPTION '094 PRE: financial_schema.settlement_requests is absent';
    END IF;
    IF to_regclass('financial_schema.provider_webhook_events') IS NULL THEN
        RAISE EXCEPTION '094 PRE: financial_schema.provider_webhook_events is absent';
    END IF;
    IF to_regprocedure('public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)') IS NULL THEN
        RAISE EXCEPTION '094 PRE: confirm_refund_via_webhook is absent';
    END IF;
    IF to_regprocedure('public.submit_refund_execution(uuid,varchar,varchar,text,uuid)') IS NULL THEN
        RAISE EXCEPTION '094 PRE: submit_refund_execution is absent';
    END IF;
END
$i7ws1_pre$;

-- ============================================================================
-- SECTION 1: prepare_refund_instruction - bounded retry
-- ============================================================================
CREATE OR REPLACE FUNCTION public.prepare_refund_instruction(
    p_refund_id UUID,
    p_provider VARCHAR,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_caller UUID;
    v_role TEXT;
    v_refund financial_schema.refund_instructions%ROWTYPE;
    v_existing financial_schema.refund_outbound_instructions%ROWTYPE;
    v_id UUID;
    v_instruction_ref TEXT;
    v_failed_count INTEGER;
    v_retry_limit INTEGER;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may prepare a refund instruction';
    END IF;

    IF p_provider IS NULL OR btrim(p_provider) = '' OR length(p_provider) > 50 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER: provider must be 1..50 characters';
    END IF;

    SELECT * INTO v_refund
    FROM financial_schema.refund_instructions
    WHERE id = p_refund_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_refund.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_NOT_FOUND: refund % not found', p_refund_id;
    END IF;

    IF v_refund.status <> 'AUTHORIZED' THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status %, must be AUTHORIZED to prepare', p_refund_id, v_refund.status;
    END IF;

    -- Idempotent: return existing active instruction if present.
    SELECT * INTO v_existing
    FROM financial_schema.refund_outbound_instructions
    WHERE refund_id = p_refund_id
      AND is_deleted = FALSE
      AND status IN ('PREPARED', 'SUBMITTED', 'ACCEPTED')
    FOR UPDATE;

    IF v_existing.id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'refund_instruction_exists',
            'instruction_id', v_existing.id::text,
            'instruction_reference', v_existing.instruction_reference,
            'refund_id', p_refund_id::text,
            'status', v_existing.status,
            'provider', v_existing.provider,
            'funds_moved', FALSE,
            'message', 'Refund instruction already exists for this refund.'
        );
    END IF;

    -- Bounded retry: a refund that has exhausted its failed-attempt budget must
    -- not silently spawn unlimited new provider submissions.
    SELECT COUNT(*) INTO v_failed_count
    FROM financial_schema.refund_outbound_instructions
    WHERE refund_id = p_refund_id
      AND status = 'FAILED'
      AND is_deleted = FALSE;

    SELECT COALESCE(
        (SELECT max_attempts
         FROM financial_schema.refund_outbound_instructions
         WHERE refund_id = p_refund_id AND is_deleted = FALSE
         ORDER BY created_at DESC
         LIMIT 1),
        5
    ) INTO v_retry_limit;

    IF v_failed_count >= v_retry_limit THEN
        RAISE EXCEPTION 'REFUND_RETRY_EXHAUSTED: refund % has % failed attempts (limit %)',
            p_refund_id, v_failed_count, v_retry_limit;
    END IF;

    v_id := gen_random_uuid();
    v_instruction_ref := 'RFDI-' || v_id::text;

    INSERT INTO financial_schema.refund_outbound_instructions (
        id, refund_id, instruction_reference, provider, status,
        attempts, max_attempts, next_attempt_at, correlation_id, version, is_deleted
    ) VALUES (
        v_id, p_refund_id, v_instruction_ref, p_provider, 'PREPARED',
        0, 5, now(), p_correlation_id, 1, FALSE
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'refund_instruction_prepared',
        'instruction_id', v_id::text,
        'instruction_reference', v_instruction_ref,
        'refund_id', p_refund_id::text,
        'status', 'PREPARED',
        'provider', p_provider,
        'attempt', v_failed_count + 1,
        'retry_limit', v_retry_limit,
        'funds_moved', FALSE,
        'external_execution', 'NOT_SUBMITTED',
        'message', 'Refund instruction prepared. It requires service-role submission before external execution.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) TO authenticated;

COMMENT ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) IS
  'I-7 WS1: prepares a refund outbound instruction with a bounded failed-attempt limit. Refund status stays AUTHORIZED; outbound instruction becomes PREPARED. No funds moved. Idempotent.';

-- ============================================================================
-- SECTION 2: confirm_refund_via_webhook - finality semantics
-- ============================================================================
CREATE OR REPLACE FUNCTION public.confirm_refund_via_webhook(
    p_instruction_id UUID,
    p_provider_reference VARCHAR,
    p_callback_status VARCHAR,
    p_confirmed_amount NUMERIC,
    p_confirmed_currency VARCHAR,
    p_recipient_id UUID,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_caller UUID;
    v_instruction financial_schema.refund_outbound_instructions%ROWTYPE;
    v_refund financial_schema.refund_instructions%ROWTYPE;
    v_status VARCHAR;
    v_provider_ref VARCHAR;
BEGIN
    v_caller := auth.uid();
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: refund confirmation requires the trusted service_role webhook ingress';
    END IF;

    v_status := UPPER(COALESCE(p_callback_status, ''));
    v_provider_ref := btrim(COALESCE(p_provider_reference, ''));

    SELECT * INTO v_instruction
    FROM financial_schema.refund_outbound_instructions
    WHERE id = p_instruction_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_instruction.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_INSTRUCTION_NOT_FOUND: refund instruction % not found', p_instruction_id;
    END IF;

    IF v_provider_ref = '' OR length(v_provider_ref) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_REFERENCE: a provider reference of 1..255 characters is required';
    END IF;

    SELECT * INTO v_refund
    FROM financial_schema.refund_instructions
    WHERE id = v_instruction.refund_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_refund.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_NOT_FOUND: refund % not found', v_instruction.refund_id;
    END IF;

    -- Idempotent replay. Provider reference substitution is still rejected.
    IF v_refund.status = 'CONFIRMED' THEN
        IF v_instruction.provider_execution_reference IS NOT NULL
           AND v_instruction.provider_execution_reference IS DISTINCT FROM v_provider_ref THEN
            RAISE EXCEPTION 'PROVIDER_REFERENCE_MISMATCH: refund instruction % is bound to execution reference %, not %',
                p_instruction_id, v_instruction.provider_execution_reference, v_provider_ref;
        END IF;
        RETURN jsonb_build_object(
            'success', true,
            'action', 'refund_already_confirmed',
            'instruction_id', p_instruction_id::text,
            'refund_id', v_instruction.refund_id::text,
            'refund_status', 'CONFIRMED',
            'provider_reference', v_provider_ref,
            'funds_moved', TRUE,
            'external_execution', 'PROVIDER_CONFIRMED',
            'accounting_status', 'DEFERRED',
            'accounting_recognized', FALSE,
            'message', 'Refund already confirmed. Idempotent replay.'
        );
    END IF;

    IF v_instruction.status <> 'ACCEPTED' THEN
        RAISE EXCEPTION 'REFUND_INSTRUCTION_NOT_ACCEPTED: refund instruction % is in status %, must be ACCEPTED for confirmation', p_instruction_id, v_instruction.status;
    END IF;

    IF v_refund.status <> 'AWAITING_EXTERNAL_CONFIRMATION' THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status %, must be AWAITING_EXTERNAL_CONFIRMATION for confirmation', v_instruction.refund_id, v_refund.status;
    END IF;

    -- Explicit provider failure: no funds are treated as refunded. The refund
    -- returns to AUTHORIZED so a bounded re-prepare is possible.
    IF v_status IN ('FAILED', 'CANCELLED', 'REJECTED') THEN
        UPDATE financial_schema.refund_outbound_instructions
        SET status = 'FAILED',
            provider_execution_reference = COALESCE(v_instruction.provider_execution_reference, v_provider_ref),
            last_error = left(COALESCE(NULLIF(v_status, ''), 'Provider reported failure'), 500),
            updated_at = now(),
            version = version + 1
        WHERE id = p_instruction_id AND is_deleted = FALSE;

        UPDATE financial_schema.refund_instructions
        SET status = 'AUTHORIZED',
            updated_at = now(),
            updated_by = v_caller,
            correlation_id = COALESCE(p_correlation_id, correlation_id),
            version = COALESCE(version, 1) + 1
        WHERE id = v_instruction.refund_id AND is_deleted = FALSE;

        RETURN jsonb_build_object(
            'success', true,
            'action', 'refund_confirmation_failed',
            'instruction_id', p_instruction_id::text,
            'refund_id', v_instruction.refund_id::text,
            'refund_status', 'AUTHORIZED',
            'instruction_status', 'FAILED',
            'provider_reference', v_provider_ref,
            'funds_moved', FALSE,
            'external_execution', 'PROVIDER_REPORTED_FAILURE',
            'accounting_status', 'NOT_APPLICABLE',
            'accounting_recognized', FALSE,
            'message', 'Provider reported refund failure. No funds are treated as refunded; the refund may be re-prepared within the bounded retry limit.'
        );
    END IF;

    IF v_status NOT IN ('COMPLETED', 'CONFIRMED', 'SUCCESS', 'EXECUTED') THEN
        RAISE EXCEPTION 'INVALID_CALLBACK_STATUS: % is not a valid refund callback status', p_callback_status;
    END IF;

    IF p_confirmed_amount IS NULL
       OR v_refund.amount IS NULL
       OR abs(p_confirmed_amount - v_refund.amount) >= 0.005 THEN
        RAISE EXCEPTION 'CONFIRMED_AMOUNT_MISMATCH: provider confirmed % but refund authorises %',
            p_confirmed_amount, v_refund.amount;
    END IF;

    IF UPPER(COALESCE(p_confirmed_currency, '')) IS DISTINCT FROM UPPER(COALESCE(v_refund.currency, '')) THEN
        RAISE EXCEPTION 'CONFIRMED_CURRENCY_MISMATCH: provider confirmed % but refund currency is %',
            p_confirmed_currency, v_refund.currency;
    END IF;

    IF p_recipient_id IS DISTINCT FROM v_refund.recipient_id THEN
        RAISE EXCEPTION 'CONFIRMED_RECIPIENT_MISMATCH: provider recipient % does not match refund recipient %',
            p_recipient_id, v_refund.recipient_id;
    END IF;

    UPDATE financial_schema.refund_outbound_instructions
    SET status = 'CONFIRMED',
        provider_execution_reference = COALESCE(v_instruction.provider_execution_reference, v_provider_ref),
        updated_at = now(),
        version = version + 1
    WHERE id = p_instruction_id AND is_deleted = FALSE;

    -- External execution confirmation only. No ledger entry is created here;
    -- refund accounting (fee reversal, clearing, partial refunds, chargebacks)
    -- remains an explicit LA decision.
    UPDATE financial_schema.refund_instructions
    SET status = 'CONFIRMED',
        external_confirmation_status = 'CONFIRMED',
        external_execution_reference = COALESCE(v_instruction.provider_execution_reference, v_provider_ref),
        confirmed_at = now(),
        updated_at = now(),
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = COALESCE(version, 1) + 1
    WHERE id = v_instruction.refund_id AND is_deleted = FALSE;

    IF (SELECT status FROM financial_schema.refund_instructions WHERE id = v_instruction.refund_id) <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: refund % is not CONFIRMED', v_instruction.refund_id;
    END IF;
    IF (SELECT status FROM financial_schema.refund_outbound_instructions WHERE id = p_instruction_id) <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: refund instruction % is not CONFIRMED', p_instruction_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'refund_confirmed_and_completed',
        'instruction_id', p_instruction_id::text,
        'refund_id', v_instruction.refund_id::text,
        'refund_status', 'CONFIRMED',
        'instruction_status', 'CONFIRMED',
        'provider_reference', v_provider_ref,
        'amount', v_refund.amount,
        'currency', v_refund.currency,
        'recipient_id', v_refund.recipient_id::text,
        'funds_moved', TRUE,
        'external_execution', 'PROVIDER_CONFIRMED',
        'accounting_status', 'DEFERRED',
        'accounting_recognized', FALSE,
        'message', 'Refund externally confirmed. No NexCargo ledger entry is created by this RPC; accounting treatment is deferred pending LA decision.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) TO service_role;

COMMENT ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) IS
  'I-7 WS1: the only path that may externally confirm a refund. Validates provider reference/amount/currency/recipient. Idempotent on already-CONFIRMED refunds. External confirmation is NOT accounting completion; no ledger entry is created. Service-role only.';

-- ============================================================================
-- SECTION 3: recover_refund_instruction - bounded re-arm
-- ============================================================================
CREATE OR REPLACE FUNCTION public.recover_refund_instruction(
    p_instruction_id UUID,
    p_reason TEXT DEFAULT NULL,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_instruction financial_schema.refund_outbound_instructions%ROWTYPE;
    v_refund financial_schema.refund_instructions%ROWTYPE;
    v_failed_count INTEGER;
    v_retry_limit INTEGER;
BEGIN
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: refund recovery requires the trusted service_role context';
    END IF;

    SELECT * INTO v_instruction
    FROM financial_schema.refund_outbound_instructions
    WHERE id = p_instruction_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_instruction.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_INSTRUCTION_NOT_FOUND: refund instruction % not found', p_instruction_id;
    END IF;

    IF v_instruction.status <> 'FAILED' THEN
        RAISE EXCEPTION 'REFUND_INSTRUCTION_NOT_FAILED: refund instruction % is in status %, cannot recover', p_instruction_id, v_instruction.status;
    END IF;

    SELECT * INTO v_refund
    FROM financial_schema.refund_instructions
    WHERE id = v_instruction.refund_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_refund.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_NOT_FOUND: refund % not found', v_instruction.refund_id;
    END IF;

    IF v_refund.status NOT IN ('AUTHORIZED', 'AWAITING_EXTERNAL_CONFIRMATION', 'FAILED') THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status %, cannot recover', v_refund.id, v_refund.status;
    END IF;

    SELECT COUNT(*) INTO v_failed_count
    FROM financial_schema.refund_outbound_instructions
    WHERE refund_id = v_refund.id AND status = 'FAILED' AND is_deleted = FALSE;

    SELECT COALESCE(
        (SELECT max_attempts
         FROM financial_schema.refund_outbound_instructions
         WHERE refund_id = v_refund.id AND is_deleted = FALSE
         ORDER BY created_at DESC
         LIMIT 1),
        5
    ) INTO v_retry_limit;

    IF v_failed_count > v_retry_limit OR v_instruction.attempts >= v_instruction.max_attempts THEN
        RAISE EXCEPTION 'REFUND_RETRY_EXHAUSTED: refund instruction % has exhausted its retry budget', p_instruction_id;
    END IF;

    UPDATE financial_schema.refund_outbound_instructions
    SET status = 'PREPARED',
        next_attempt_at = now(),
        last_error = left(COALESCE(NULLIF(p_reason, ''), v_instruction.last_error), 500),
        updated_at = now(),
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = version + 1
    WHERE id = p_instruction_id AND is_deleted = FALSE;

    UPDATE financial_schema.refund_instructions
    SET status = 'AUTHORIZED',
        updated_at = now(),
        updated_by = auth.uid(),
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = COALESCE(version, 1) + 1
    WHERE id = v_refund.id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'refund_instruction_requeued',
        'instruction_id', p_instruction_id::text,
        'refund_id', v_refund.id::text,
        'refund_status', 'AUTHORIZED',
        'instruction_status', 'PREPARED',
        'attempts', v_instruction.attempts,
        'max_attempts', v_instruction.max_attempts,
        'funds_moved', FALSE,
        'external_execution', 'NOT_SUBMITTED',
        'message', 'Failed refund instruction re-armed for a bounded service-role resubmission.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.recover_refund_instruction(UUID, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.recover_refund_instruction(UUID, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.recover_refund_instruction(UUID, TEXT, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.recover_refund_instruction(UUID, TEXT, UUID) TO service_role;

COMMENT ON FUNCTION public.recover_refund_instruction(UUID, TEXT, UUID) IS
  'I-7 WS1: re-arms an explicitly FAILED refund outbound instruction for a bounded service-role resubmission. Never marks funds moved. Service-role only.';

-- ============================================================================
-- SECTION 4: recover_failed_settlement_instruction - re-enter approval
-- ============================================================================
CREATE OR REPLACE FUNCTION public.recover_failed_settlement_instruction(
    p_settlement_id UUID,
    p_reason TEXT DEFAULT NULL,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_settlement financial_schema.settlement_requests%ROWTYPE;
    v_caller UUID;
    v_role TEXT;
    v_new_version INTEGER;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role <> 'SUPER_ADMIN' THEN
        RAISE EXCEPTION 'ACCESS_DENIED_RECOVERY: only SUPER_ADMIN may recover a failed settlement instruction';
    END IF;

    IF p_reason IS NULL OR btrim(p_reason) = '' THEN
        RAISE EXCEPTION 'INVALID_REASON: an explicit recovery reason is required';
    END IF;

    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE id = p_settlement_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_settlement.id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_FOUND: settlement request % not found', p_settlement_id;
    END IF;

    IF v_settlement.approval_status <> 'FAILED' THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_FAILED: settlement % is in status %, cannot recover', p_settlement_id, v_settlement.approval_status;
    END IF;

    IF COALESCE(v_settlement.retry_count, 0) >= 3 THEN
        RAISE EXCEPTION 'SETTLEMENT_RETRY_EXHAUSTED: settlement % has reached the retry limit', p_settlement_id;
    END IF;

    -- Return to PENDING and clear the old instruction reference so the normal
    -- SUPER_ADMIN approval + execute path can issue a fresh instruction. This
    -- function never authorizes or moves funds by itself.
    v_new_version := COALESCE(v_settlement.version, 1) + 1;
    UPDATE financial_schema.settlement_requests
    SET approval_status = 'PENDING',
        bank_execution_reference = NULL,
        failure_reason = NULL,
        updated_at = now(),
        version = v_new_version,
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id)
    WHERE id = p_settlement_id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'settlement_instruction_recovered_for_approval',
        'settlement_id', v_settlement.id::text,
        'escrow_id', v_settlement.escrow_id::text,
        'approval_status', 'PENDING',
        'retry_count', COALESCE(v_settlement.retry_count, 0),
        'funds_moved', FALSE,
        'external_execution', 'NOT_INSTRUCTED',
        'recovery_reason', left(p_reason, 500),
        'message', 'Settlement returned to PENDING for a fresh SUPER_ADMIN approval and instruction. No funds moved.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.recover_failed_settlement_instruction(UUID, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.recover_failed_settlement_instruction(UUID, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.recover_failed_settlement_instruction(UUID, TEXT, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.recover_failed_settlement_instruction(UUID, TEXT, UUID) TO authenticated;

COMMENT ON FUNCTION public.recover_failed_settlement_instruction(UUID, TEXT, UUID) IS
  'I-7 WS1: SUPER_ADMIN-only recovery for an explicitly FAILED settlement. Returns it to PENDING with no instruction reference; normal approval/instruction follows. Never moves funds.';

-- ============================================================================
-- SECTION 5: recover_provider_webhook_events - stale claim recovery
-- ============================================================================
CREATE OR REPLACE FUNCTION public.recover_provider_webhook_events(
    p_limit INTEGER DEFAULT 100,
    p_stall_timeout_seconds INTEGER DEFAULT 300
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    v_limit INTEGER;
    v_stall INTEGER;
    v_recovered_count INTEGER := 0;
    v_recovered_ids UUID[] := ARRAY[]::UUID[];
    v_review_ids UUID[];
BEGIN
    IF auth.role() IS DISTINCT FROM 'service_role' THEN
        RAISE EXCEPTION 'ACCESS_DENIED: recover_provider_webhook_events requires service_role';
    END IF;

    v_limit := LEAST(GREATEST(COALESCE(p_limit, 100), 1), 1000);
    v_stall := GREATEST(COALESCE(p_stall_timeout_seconds, 300), 1);

    WITH candidates AS (
        SELECT e.id
        FROM financial_schema.provider_webhook_events e
        WHERE e.status = 'PROCESSING'
          AND e.claimed_at IS NOT NULL
          AND e.claimed_at < now() - make_interval(secs => v_stall)
          AND e.attempts < e.max_attempts
        ORDER BY e.claimed_at ASC
        LIMIT v_limit
        FOR UPDATE SKIP LOCKED
    ), recovered AS (
        UPDATE financial_schema.provider_webhook_events e
        SET status = 'FAILED',
            claimed_by = NULL,
            claimed_at = NULL,
            next_attempt_at = now(),
            last_error = 'RECOVERED_STALE_CLAIM',
            updated_at = now(),
            version = e.version + 1
        FROM candidates c
        WHERE e.id = c.id
        RETURNING e.id
    )
    SELECT COUNT(*), COALESCE(array_agg(id), ARRAY[]::UUID[])
    INTO v_recovered_count, v_recovered_ids
    FROM recovered;

    -- Stale claims that exhausted their attempt budget are ambiguous: do not
    -- silently mark them processed or failed. Surface them for manual review.
    SELECT COALESCE(array_agg(e.id), ARRAY[]::UUID[])
    INTO v_review_ids
    FROM financial_schema.provider_webhook_events e
    WHERE e.status = 'PROCESSING'
      AND e.claimed_at IS NOT NULL
      AND e.claimed_at < now() - make_interval(secs => v_stall)
      AND e.attempts >= e.max_attempts;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'provider_webhook_events_recovered',
        'recovered_count', v_recovered_count,
        'recovered_event_ids', to_jsonb(v_recovered_ids),
        'manual_review_event_ids', to_jsonb(COALESCE(v_review_ids, ARRAY[]::UUID[])),
        'stall_timeout_seconds', v_stall,
        'message', 'Stale webhook claims were made retryable. Exhausted/ambiguous events remain for manual review.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.recover_provider_webhook_events(INTEGER, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.recover_provider_webhook_events(INTEGER, INTEGER) FROM anon;
REVOKE ALL ON FUNCTION public.recover_provider_webhook_events(INTEGER, INTEGER) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.recover_provider_webhook_events(INTEGER, INTEGER) TO service_role;

COMMENT ON FUNCTION public.recover_provider_webhook_events(INTEGER, INTEGER) IS
  'I-7 WS1: callable recovery for stale PROCESSING provider webhook events. Makes them retryable within bounded attempts and reports exhausted/ambiguous events for manual review. Service-role only. Does not confirm financial actions.';

-- ============================================================================
-- SECTION 6: least-privilege table grants
-- ============================================================================
-- All authoritative writes run through SECURITY DEFINER RPCs owned by postgres.
-- Direct DML by client/service roles bypasses those guards and is removed.
REVOKE INSERT, UPDATE, DELETE ON financial_schema.escrow_records FROM authenticated, service_role;
REVOKE INSERT, UPDATE, DELETE ON financial_schema.settlement_requests FROM authenticated, service_role;

-- ============================================================================
-- SECTION 7: Post-state assertions
-- ============================================================================
DO $i7ws1_post$
DECLARE
    v_def TEXT;
    v_hash TEXT;
    v_expected RECORD;
BEGIN
    -- 7.1 Refund functions exist and are SECDEF with a pinned search_path.
    IF to_regprocedure('public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)') IS NULL THEN
        RAISE EXCEPTION '094 POST: confirm_refund_via_webhook is absent';
    END IF;
    IF to_regprocedure('public.recover_refund_instruction(uuid,text,uuid)') IS NULL THEN
        RAISE EXCEPTION '094 POST: recover_refund_instruction is absent';
    END IF;
    IF to_regprocedure('public.recover_failed_settlement_instruction(uuid,text,uuid)') IS NULL THEN
        RAISE EXCEPTION '094 POST: recover_failed_settlement_instruction is absent';
    END IF;
    IF to_regprocedure('public.recover_provider_webhook_events(integer,integer)') IS NULL THEN
        RAISE EXCEPTION '094 POST: recover_provider_webhook_events is absent';
    END IF;

    FOR v_expected IN
        SELECT * FROM (VALUES
            ('public.prepare_refund_instruction(uuid,character varying,uuid)'),
            ('public.confirm_refund_via_webhook(uuid,character varying,character varying,numeric,character varying,uuid,uuid)'),
            ('public.recover_refund_instruction(uuid,text,uuid)'),
            ('public.recover_failed_settlement_instruction(uuid,text,uuid)')
        ) AS t(signature)
    LOOP
        SELECT pg_get_functiondef(to_regprocedure(v_expected.signature)) INTO v_def;
        IF v_def IS NULL OR NOT EXISTS (
            SELECT 1 FROM pg_proc p
            WHERE p.oid = to_regprocedure(v_expected.signature)
              AND p.prosecdef
              AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
        ) THEN
            RAISE EXCEPTION '094 POST: % is not SECDEF with the pinned search_path', v_expected.signature;
        END IF;
    END LOOP;

    IF NOT EXISTS (
        SELECT 1 FROM pg_proc p
        WHERE p.oid = to_regprocedure('public.recover_provider_webhook_events(integer,integer)')
          AND p.prosecdef
          AND p.proconfig @> ARRAY['search_path=pg_catalog, pg_temp']
    ) THEN
        RAISE EXCEPTION '094 POST: recover_provider_webhook_events is not SECDEF with the pinned search_path';
    END IF;

    -- 7.2 Refund recovery is service_role-only; settlement recovery is
    -- authenticated with an in-function SUPER_ADMIN check.
    IF NOT has_function_privilege('service_role','public.recover_refund_instruction(uuid,text,uuid)','EXECUTE')
       OR has_function_privilege('authenticated','public.recover_refund_instruction(uuid,text,uuid)','EXECUTE')
       OR has_function_privilege('anon','public.recover_refund_instruction(uuid,text,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '094 POST: recover_refund_instruction grants are not service_role-only';
    END IF;
    IF NOT has_function_privilege('service_role','public.recover_provider_webhook_events(integer,integer)','EXECUTE')
       OR has_function_privilege('authenticated','public.recover_provider_webhook_events(integer,integer)','EXECUTE')
       OR has_function_privilege('anon','public.recover_provider_webhook_events(integer,integer)','EXECUTE') THEN
        RAISE EXCEPTION '094 POST: recover_provider_webhook_events grants are not service_role-only';
    END IF;
    IF NOT has_function_privilege('authenticated','public.recover_failed_settlement_instruction(uuid,text,uuid)','EXECUTE')
       OR has_function_privilege('anon','public.recover_failed_settlement_instruction(uuid,text,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '094 POST: recover_failed_settlement_instruction grants are not authenticated-only';
    END IF;
    IF NOT has_function_privilege('service_role','public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)','EXECUTE')
       OR has_function_privilege('authenticated','public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '094 POST: confirm_refund_via_webhook grants are not service_role-only';
    END IF;

    -- 7.3 External confirmation must not silently claim accounting completion.
    SELECT pg_get_functiondef(to_regprocedure('public.confirm_refund_via_webhook(uuid,character varying,character varying,numeric,character varying,uuid,uuid)')) INTO v_def;
    IF position('accounting_recognized' IN v_def) = 0
       OR position('accounting_status' IN v_def) = 0 THEN
        RAISE EXCEPTION '094 POST: refund confirmation does not expose accounting semantics';
    END IF;

    -- 7.4 Direct DML over-grants removed; read access preserved.
    IF has_table_privilege('authenticated','financial_schema.escrow_records','UPDATE')
       OR has_table_privilege('service_role','financial_schema.escrow_records','UPDATE')
       OR has_table_privilege('authenticated','financial_schema.settlement_requests','INSERT')
       OR has_table_privilege('service_role','financial_schema.settlement_requests','INSERT')
       OR has_table_privilege('authenticated','financial_schema.settlement_requests','UPDATE')
       OR has_table_privilege('service_role','financial_schema.settlement_requests','UPDATE') THEN
        RAISE EXCEPTION '094 POST: direct financial DML privileges remain';
    END IF;
    IF NOT has_table_privilege('authenticated','financial_schema.escrow_records','SELECT')
       OR NOT has_table_privilege('service_role','financial_schema.settlement_requests','SELECT') THEN
        RAISE EXCEPTION '094 POST: required financial read privileges were removed';
    END IF;

    -- 7.5 Protected I-6/I-7 function definitions must remain pinned.
    FOR v_expected IN
        SELECT * FROM (VALUES
            ('public.approve_settlement(uuid,uuid)', '762a6360e91aed28e439b78664ae74ea'),
            ('public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)', 'a0c707f6a7dadb96bf675837bf5025fe'),
            ('public.initiate_payment_intent(uuid,character varying,uuid)', 'a46b817f5b77e6afa99e64ad31a086f5'),
            ('public.accept_and_finalize_contract(uuid,uuid)', 'c32f0e9dda8457837c9a515a024eaffe'),
            ('public.complete_contract(uuid,uuid)', '587acdd250a4b7cc347fedd91321f736'),
            ('public.get_escrow_with_details(uuid)', 'a3612afc7e9858f365a7db3ac51b9c6c'),
            ('public.update_platform_fee_config(numeric,uuid)', 'b07ddb8422d658227283c8421f86ad1a'),
            ('public.raise_dispute_hold(uuid,text,uuid)', '30ada0881601c8b9cad81be14966386d')
        ) AS t(signature, def_hash)
    LOOP
        SELECT md5(pg_get_functiondef(to_regprocedure(v_expected.signature))) INTO v_hash;
        IF v_hash IS DISTINCT FROM v_expected.def_hash THEN
            RAISE EXCEPTION '094 POST: protected function % hash changed (% != %)',
                v_expected.signature, v_hash, v_expected.def_hash;
        END IF;
    END LOOP;
END
$i7ws1_post$;

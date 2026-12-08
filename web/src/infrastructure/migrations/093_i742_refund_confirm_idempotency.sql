-- ============================================================================
-- NexCargo Migration 093 - I-7.4.2 Refund Confirmation Idempotency Fix
--
-- Scope (LA-authorized, I-7.4.2):
--   Fix confirm_refund_via_webhook() so that a duplicate confirmation of an
--   already-CONFIRMED refund returns idempotent success instead of failing with
--   REFUND_INSTRUCTION_NOT_ACCEPTED.
--
-- The idempotency check on refund_instructions.status = 'CONFIRMED' must run
-- before the instruction ACCEPTED requirement, so that a replayed confirmation
-- callback after successful completion is handled gracefully. Provider reference
-- substitution is still rejected even on confirmed refunds.
--
-- ROLLBACK (forward-only file; only with LA authorization):
--   Restore the 092 version of public.confirm_refund_via_webhook();
--   DELETE FROM supabase_migrations.schema_migrations
--     WHERE name = '093_i742_refund_confirm_idempotency';
-- ============================================================================

DO $i743_pre$
BEGIN
  IF to_regclass('financial_schema.refund_instructions') IS NULL THEN
    RAISE EXCEPTION '093 PRE: financial_schema.refund_instructions is absent';
  END IF;
  IF to_regclass('financial_schema.refund_outbound_instructions') IS NULL THEN
    RAISE EXCEPTION '093 PRE: financial_schema.refund_outbound_instructions is absent';
  END IF;
  IF to_regprocedure('public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)') IS NULL THEN
    RAISE EXCEPTION '093 PRE: confirm_refund_via_webhook is absent';
  END IF;
END
$i743_pre$;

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
    -- External confirmation is reserved for the trusted service_role webhook
    -- ingress. A client or participant can never mark a refund CONFIRMED.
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

    -- Provider reference validation (applies even to idempotent replays).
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

    -- Idempotent: already confirmed. Provider reference must still match to
    -- prevent reference substitution on a completed refund.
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

    -- Only ACCEPTED instructions can be newly confirmed.
    IF v_instruction.status <> 'ACCEPTED' THEN
        RAISE EXCEPTION 'REFUND_INSTRUCTION_NOT_ACCEPTED: refund instruction % is in status %, must be ACCEPTED for confirmation', p_instruction_id, v_instruction.status;
    END IF;

    IF v_refund.status <> 'AWAITING_EXTERNAL_CONFIRMATION' THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status %, must be AWAITING_EXTERNAL_CONFIRMATION for confirmation', v_instruction.refund_id, v_refund.status;
    END IF;

    -- Failure callbacks: record failure, do not regress any confirmed state.
    IF v_status IN ('FAILED', 'CANCELLED', 'REJECTED') THEN
        UPDATE financial_schema.refund_outbound_instructions
        SET status = 'FAILED',
            provider_execution_reference = COALESCE(v_instruction.provider_execution_reference, v_provider_ref),
            last_error = left(COALESCE(NULLIF(v_status, ''), 'Provider reported failure'), 500),
            updated_at = now(),
            version = version + 1
        WHERE id = p_instruction_id AND is_deleted = FALSE;

        -- An explicit provider failure is not ambiguous: no funds are treated as
        -- refunded. Return the refund to AUTHORIZED so an operator can re-prepare
        -- within the bounded retry limit instead of stranding it in
        -- AWAITING_EXTERNAL_CONFIRMATION forever.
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

    -- Validate amount against authorized refund (not against provider claim alone).
    IF p_confirmed_amount IS NULL
       OR v_refund.amount IS NULL
       OR abs(p_confirmed_amount - v_refund.amount) >= 0.005 THEN
        RAISE EXCEPTION 'CONFIRMED_AMOUNT_MISMATCH: provider confirmed % but refund authorises %',
            p_confirmed_amount, v_refund.amount;
    END IF;

    -- Validate currency against authorized refund.
    IF UPPER(COALESCE(p_confirmed_currency, '')) IS DISTINCT FROM UPPER(COALESCE(v_refund.currency, '')) THEN
        RAISE EXCEPTION 'CONFIRMED_CURRENCY_MISMATCH: provider confirmed % but refund currency is %',
            p_confirmed_currency, v_refund.currency;
    END IF;

    -- Validate recipient against authorized refund.
    IF p_recipient_id IS DISTINCT FROM v_refund.recipient_id THEN
        RAISE EXCEPTION 'CONFIRMED_RECIPIENT_MISMATCH: provider recipient % does not match refund recipient %',
            p_recipient_id, v_refund.recipient_id;
    END IF;

    -- Update instruction to CONFIRMED.
    UPDATE financial_schema.refund_outbound_instructions
    SET status = 'CONFIRMED',
        provider_execution_reference = COALESCE(v_instruction.provider_execution_reference, v_provider_ref),
        updated_at = now(),
        version = version + 1
    WHERE id = p_instruction_id AND is_deleted = FALSE;

    -- Update refund to CONFIRMED. No ledger entry is created here; accounting
    -- treatment is deferred pending LA decision (I-7.4.3 scope).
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

    -- Post-state assertions.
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
  'I-7.4.2: the only path that may externally confirm a refund. Binds provider reference to an accepted instruction, validates amount/currency/recipient against refund_instructions, sets external confirmation. Idempotent on already-CONFIRMED refunds. Service-role webhook ingress only. No ledger entry is created; accounting treatment deferred pending LA decision.';

DO $i743_post$
DECLARE
    v_def TEXT;
BEGIN
    IF to_regprocedure('public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)') IS NULL THEN
        RAISE EXCEPTION '093 POST: confirm_refund_via_webhook is absent';
    END IF;
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'confirm_refund_via_webhook';
    IF v_def IS NULL THEN
        RAISE EXCEPTION '093 POST: confirm_refund_via_webhook is absent';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = 'confirm_refund_via_webhook'
          AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
    ) THEN
        RAISE EXCEPTION '093 POST: confirm_refund_via_webhook is not SECDEF with pinned search_path';
    END IF;
    IF NOT has_function_privilege('service_role', 'public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '093 POST: confirm_refund_via_webhook not executable by service_role';
    END IF;
    IF has_function_privilege('authenticated', 'public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)','EXECUTE')
       OR has_function_privilege('anon', 'public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '093 POST: confirm_refund_via_webhook grants are not service_role-only';
    END IF;

    -- Idempotency: the refund CONFIRMED check must appear before the instruction
    -- ACCEPTED requirement so duplicate confirmations succeed.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'confirm_refund_via_webhook';
    IF position('refund_already_confirmed' IN v_def) = 0 THEN
        RAISE EXCEPTION '093 POST: confirm_refund_via_webhook lacks idempotent already-confirmed path';
    END IF;
END
$i743_post$;

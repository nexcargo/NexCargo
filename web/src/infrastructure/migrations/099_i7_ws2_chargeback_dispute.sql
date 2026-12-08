-- ============================================================================
-- NexCargo Migration 099 - I-7 Workstream 2 Chargebacks and Dispute Allocation
--
-- Scope (LA-authorized, I-7 WS2):
--   1. escrow_financial_position() extended with chargeback holds: an open
--      chargeback blocks settlement/refund of the disputed value; an accepted
--      chargeback is a confirmed outflow. It never reverses a settlement.
--   2. ingest_chargeback(): provider/bank notification ingress (service_role).
--      Records evidence only; no accounting.
--   3. decide_chargeback(): ADMIN/SUPER_ADMIN decision. Only ACCEPTED writes a
--      CHARGEBACK ledger pair, once. No automatic settlement reversal.
--   4. resolve_dispute_financial_outcome(): D8 now requires explicit shipper
--      refund and transporter release amounts that reconcile to the held balance.
--
-- Chargebacks remain distinct from platform refunds: different origin, evidence,
-- deadlines, lifecycle and journal type.
--
-- ROLLBACK: forward-only. Restoring the 097 position function or the 088 dispute
-- function requires a new, explicitly authorized migration.
-- ============================================================================

DO $ws2_chargeback_pre$
BEGIN
  IF to_regclass('financial_schema.chargeback_cases') IS NULL THEN
    RAISE EXCEPTION '099 PRE: migration 096 has not been applied';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'logistics_schema'
      AND table_name = 'dispute_cases'
      AND column_name = 'resolution_refund_amount'
  ) THEN
    RAISE EXCEPTION '099 PRE: dispute allocation columns are absent';
  END IF;
END
$ws2_chargeback_pre$;

-- ============================================================
-- SECTION 1: Position with chargeback holds
-- ============================================================
CREATE OR REPLACE FUNCTION public.escrow_financial_position(
    p_escrow_id UUID,
    p_exclude_settlement_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $fn$
DECLARE
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_funding NUMERIC(14,2);
    v_intent_total NUMERIC(14,2);
    v_executed_settlements NUMERIC(14,2);
    v_reserved_settlements NUMERIC(14,2);
    v_confirmed_refunds_total NUMERIC(14,2);
    v_confirmed_refunds_funded NUMERIC(14,2);
    v_reserved_refunds_total NUMERIC(14,2);
    v_reserved_refunds_funded NUMERIC(14,2);
    v_recovery_outstanding NUMERIC(14,2);
    v_chargeback_open NUMERIC(14,2);
    v_chargeback_accepted NUMERIC(14,2);
    v_held NUMERIC(14,2);
    v_refundable NUMERIC(14,2);
    v_settleable NUMERIC(14,2);
BEGIN
    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found', p_escrow_id;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_intent_total
    FROM financial_schema.payment_intents
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE
      AND status = 'CONFIRMED';

    v_funding := LEAST(v_escrow.amount, v_intent_total);

    SELECT COALESCE(SUM(COALESCE(authoritative_amount, settlement_amount)), 0)
    INTO v_executed_settlements
    FROM financial_schema.settlement_requests
    WHERE escrow_id = p_escrow_id
      AND approval_status = 'EXECUTED'
      AND is_deleted = FALSE;

    SELECT COALESCE(SUM(COALESCE(authoritative_amount, settlement_amount)), 0)
    INTO v_reserved_settlements
    FROM financial_schema.settlement_requests
    WHERE escrow_id = p_escrow_id
      AND approval_status = 'APPROVED'
      AND is_deleted = FALSE
      AND (p_exclude_settlement_id IS NULL OR id <> p_exclude_settlement_id);

    SELECT
      COALESCE(SUM(amount), 0),
      COALESCE(SUM(funded_refund_amount), 0)
    INTO v_confirmed_refunds_total, v_confirmed_refunds_funded
    FROM financial_schema.refund_instructions
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE
      AND status = 'CONFIRMED';

    SELECT
      COALESCE(SUM(amount), 0),
      COALESCE(SUM(funded_refund_amount), 0)
    INTO v_reserved_refunds_total, v_reserved_refunds_funded
    FROM financial_schema.refund_instructions
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE
      AND status IN ('AUTHORIZED', 'AWAITING_EXTERNAL_CONFIRMATION');

    SELECT COALESCE(SUM(amount - recovered_amount), 0) INTO v_recovery_outstanding
    FROM financial_schema.recovery_obligations
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE
      AND status IN ('OUTSTANDING', 'PARTIALLY_RECOVERED');

    SELECT
      COALESCE(SUM(CASE WHEN status IN ('RECEIVED', 'UNDER_REVIEW') THEN amount ELSE 0 END), 0),
      COALESCE(SUM(CASE WHEN ledger_transaction_reference IS NOT NULL THEN amount ELSE 0 END), 0)
    INTO v_chargeback_open, v_chargeback_accepted
    FROM financial_schema.chargeback_cases
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE;

    v_held := v_funding
      - v_executed_settlements
      - v_reserved_settlements
      - v_confirmed_refunds_funded
      - v_reserved_refunds_funded
      - v_chargeback_open
      - v_chargeback_accepted;

    v_refundable := v_funding
      - v_confirmed_refunds_total
      - v_reserved_refunds_total
      - v_chargeback_open
      - v_chargeback_accepted;

    v_settleable := v_held;

    RETURN jsonb_build_object(
      'escrow_id', p_escrow_id::text,
      'currency', v_escrow.currency,
      'escrow_amount', v_escrow.amount,
      'confirmed_funding', v_funding,
      'confirmed_settlements', v_executed_settlements,
      'reserved_settlements', v_reserved_settlements,
      'confirmed_refunds_total', v_confirmed_refunds_total,
      'confirmed_refunds_funded', v_confirmed_refunds_funded,
      'reserved_refunds_total', v_reserved_refunds_total,
      'reserved_refunds_funded', v_reserved_refunds_funded,
      'recovery_outstanding', v_recovery_outstanding,
      'chargeback_open', v_chargeback_open,
      'chargeback_accepted', v_chargeback_accepted,
      'held_balance', v_held,
      'refundable_balance', v_refundable,
      'settleable_balance', v_settleable
    );
END;
$fn$;

REVOKE ALL ON FUNCTION public.escrow_financial_position(UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.escrow_financial_position(UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.escrow_financial_position(UUID, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.escrow_financial_position(UUID, UUID) TO service_role;

-- ============================================================
-- SECTION 2: Chargeback ingress
-- ============================================================
CREATE OR REPLACE FUNCTION public.ingest_chargeback(
    p_provider VARCHAR,
    p_provider_case_reference VARCHAR,
    p_payment_intent_id UUID,
    p_amount NUMERIC,
    p_currency VARCHAR,
    p_reason_code VARCHAR DEFAULT NULL::varchar,
    p_evidence JSONB DEFAULT '{}'::jsonb,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_intent financial_schema.payment_intents%ROWTYPE;
    v_existing financial_schema.chargeback_cases%ROWTYPE;
    v_id UUID;
    v_reference TEXT;
BEGIN
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: chargeback ingress requires the trusted service_role context';
    END IF;

    IF p_provider IS NULL OR btrim(p_provider) = '' OR length(p_provider) > 50 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER: provider must be 1..50 characters';
    END IF;
    IF p_provider_case_reference IS NULL OR btrim(p_provider_case_reference) = '' OR length(p_provider_case_reference) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_CASE_REFERENCE: a provider case reference of 1..255 characters is required';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'INVALID_CHARGEBACK_AMOUNT: chargeback amount must be positive';
    END IF;
    IF p_evidence IS NOT NULL AND octet_length(p_evidence::text) > 16384 THEN
        RAISE EXCEPTION 'INVALID_EVIDENCE: chargeback evidence exceeds 16KB';
    END IF;

    SELECT * INTO v_existing
    FROM financial_schema.chargeback_cases
    WHERE provider = btrim(p_provider)
      AND provider_case_reference = btrim(p_provider_case_reference)
    FOR UPDATE;

    IF v_existing.id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'chargeback_already_recorded',
            'chargeback_id', v_existing.id::text,
            'case_reference', v_existing.case_reference,
            'status', v_existing.status,
            'accounting_recognized', v_existing.ledger_transaction_reference IS NOT NULL,
            'funds_moved', false,
            'message', 'Chargeback already recorded. Idempotent replay.'
        );
    END IF;

    SELECT * INTO v_intent
    FROM financial_schema.payment_intents
    WHERE id = p_payment_intent_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_intent.id IS NULL THEN
        RAISE EXCEPTION 'PAYMENT_INTENT_NOT_FOUND: payment intent % not found', p_payment_intent_id;
    END IF;
    IF v_intent.status NOT IN ('CONFIRMED', 'REFUNDED') THEN
        RAISE EXCEPTION 'ORIGINAL_PAYMENT_NOT_CONFIRMED: payment intent % is in status %, only confirmed funding may be charged back',
            p_payment_intent_id, v_intent.status;
    END IF;
    IF UPPER(COALESCE(p_currency, '')) IS DISTINCT FROM UPPER(COALESCE(v_intent.currency, '')) THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: chargeback currency % does not match payment currency %',
            p_currency, v_intent.currency;
    END IF;
    IF p_amount > v_intent.amount + 0.005 THEN
        RAISE EXCEPTION 'CHARGEBACK_EXCEEDS_PAYMENT: chargeback % exceeds payment %', p_amount, v_intent.amount;
    END IF;

    v_id := gen_random_uuid();
    v_reference := 'CB-' || v_id::text;

    INSERT INTO financial_schema.chargeback_cases (
        id, case_reference, provider, provider_case_reference,
        payment_intent_id, escrow_id, amount, currency, status,
        reason_code, evidence, created_by, correlation_id, version, is_deleted
    ) VALUES (
        v_id, v_reference, btrim(p_provider), btrim(p_provider_case_reference),
        p_payment_intent_id, v_intent.escrow_id, p_amount, v_intent.currency, 'RECEIVED',
        p_reason_code, COALESCE(p_evidence, '{}'::jsonb), auth.uid(), p_correlation_id, 1, FALSE
    );

    RETURN jsonb_build_object(
        'success', true,
        'action', 'chargeback_received',
        'chargeback_id', v_id::text,
        'case_reference', v_reference,
        'status', 'RECEIVED',
        'amount', p_amount,
        'currency', v_intent.currency,
        'accounting_recognized', false,
        'funds_moved', false,
        'message', 'Chargeback recorded for review. No accounting until an authorized ACCEPTED decision.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.ingest_chargeback(VARCHAR, VARCHAR, UUID, NUMERIC, VARCHAR, VARCHAR, JSONB, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.ingest_chargeback(VARCHAR, VARCHAR, UUID, NUMERIC, VARCHAR, VARCHAR, JSONB, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.ingest_chargeback(VARCHAR, VARCHAR, UUID, NUMERIC, VARCHAR, VARCHAR, JSONB, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.ingest_chargeback(VARCHAR, VARCHAR, UUID, NUMERIC, VARCHAR, VARCHAR, JSONB, UUID) TO service_role;

-- ============================================================
-- SECTION 3: Chargeback decision and accounting
-- ============================================================
CREATE OR REPLACE FUNCTION public.decide_chargeback(
    p_chargeback_id UUID,
    p_decision VARCHAR,
    p_resolution_summary TEXT,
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
    v_case financial_schema.chargeback_cases%ROWTYPE;
    v_decision VARCHAR;
    v_ledger_ref TEXT;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may decide a chargeback';
    END IF;

    v_decision := UPPER(COALESCE(p_decision, ''));
    IF v_decision NOT IN ('UNDER_REVIEW', 'ACCEPTED', 'REJECTED', 'CLOSED') THEN
        RAISE EXCEPTION 'INVALID_DECISION: % is not a valid chargeback decision', p_decision;
    END IF;

    SELECT * INTO v_case
    FROM financial_schema.chargeback_cases
    WHERE id = p_chargeback_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_case.id IS NULL THEN
        RAISE EXCEPTION 'CHARGEBACK_NOT_FOUND: chargeback % not found', p_chargeback_id;
    END IF;

    IF v_case.status = v_decision THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'chargeback_already_' || lower(v_decision),
            'chargeback_id', v_case.id::text,
            'status', v_case.status,
            'accounting_recognized', v_case.ledger_transaction_reference IS NOT NULL,
            'funds_moved', v_case.status = 'ACCEPTED',
            'message', 'Chargeback already in the requested state. Idempotent replay.'
        );
    END IF;

    IF v_decision = 'UNDER_REVIEW' THEN
        IF v_case.status <> 'RECEIVED' THEN
            RAISE EXCEPTION 'INVALID_CHARGEBACK_TRANSITION: % -> UNDER_REVIEW is not allowed', v_case.status;
        END IF;
        UPDATE financial_schema.chargeback_cases
        SET status = 'UNDER_REVIEW', updated_at = now(), updated_by = v_caller,
            correlation_id = COALESCE(p_correlation_id, correlation_id),
            version = COALESCE(version, 1) + 1
        WHERE id = p_chargeback_id;
        RETURN jsonb_build_object(
            'success', true, 'action', 'chargeback_under_review',
            'chargeback_id', v_case.id::text, 'status', 'UNDER_REVIEW',
            'accounting_recognized', false, 'funds_moved', false,
            'message', 'Chargeback under review. No accounting recognised.'
        );
    END IF;

    IF COALESCE(btrim(p_resolution_summary), '') = '' THEN
        RAISE EXCEPTION 'RESOLUTION_SUMMARY_REQUIRED: a resolution summary is required for %', v_decision;
    END IF;

    IF v_decision = 'CLOSED' THEN
        IF v_case.status NOT IN ('ACCEPTED', 'REJECTED') THEN
            RAISE EXCEPTION 'INVALID_CHARGEBACK_TRANSITION: % -> CLOSED is not allowed', v_case.status;
        END IF;
        UPDATE financial_schema.chargeback_cases
        SET status = 'CLOSED', resolution_summary = p_resolution_summary,
            updated_at = now(), updated_by = v_caller,
            correlation_id = COALESCE(p_correlation_id, correlation_id),
            version = COALESCE(version, 1) + 1
        WHERE id = p_chargeback_id;
        RETURN jsonb_build_object(
            'success', true, 'action', 'chargeback_closed',
            'chargeback_id', v_case.id::text, 'status', 'CLOSED',
            'accounting_recognized', v_case.ledger_transaction_reference IS NOT NULL,
            'funds_moved', false,
            'message', 'Chargeback closed.'
        );
    END IF;

    IF v_case.status NOT IN ('RECEIVED', 'UNDER_REVIEW') THEN
        RAISE EXCEPTION 'INVALID_CHARGEBACK_TRANSITION: % -> % is not allowed', v_case.status, v_decision;
    END IF;

    IF v_decision = 'REJECTED' THEN
        UPDATE financial_schema.chargeback_cases
        SET status = 'REJECTED', decision_by = v_caller, decision_at = now(),
            resolution_summary = p_resolution_summary, updated_at = now(), updated_by = v_caller,
            correlation_id = COALESCE(p_correlation_id, correlation_id),
            version = COALESCE(version, 1) + 1
        WHERE id = p_chargeback_id;
        RETURN jsonb_build_object(
            'success', true, 'action', 'chargeback_rejected',
            'chargeback_id', v_case.id::text, 'status', 'REJECTED',
            'accounting_recognized', false, 'funds_moved', false,
            'message', 'Chargeback rejected. No accounting recognised; settlement hold released.'
        );
    END IF;

    -- ACCEPTED: recognise the chargeback receivable once.
    v_ledger_ref := 'TXN-CB-' || v_case.id::text;

    IF NOT EXISTS (
        SELECT 1 FROM financial_schema.financial_ledger_entries
        WHERE transaction_reference = v_ledger_ref AND is_deleted = FALSE
    ) THEN
        INSERT INTO financial_schema.financial_ledger_entries (
            transaction_reference, entry_sequence, debit_credit_type, amount, currency,
            source, destination, entry_type, reconciliation_status,
            external_ledger_reference, external_evidence_type, created_by, correlation_id
        ) VALUES
        (v_ledger_ref, 1, 'DEBIT', v_case.amount, v_case.currency,
         'CHARGEBACK_RECEIVABLE_' || v_case.currency,
         'CHARGEBACK_CLEARING_' || v_case.currency,
         'CHARGEBACK', 'ALIGNED', v_case.provider_case_reference, 'PROVIDER_WEBHOOK', v_caller, p_correlation_id),
        (v_ledger_ref, 2, 'CREDIT', v_case.amount, v_case.currency,
         'CHARGEBACK_RECEIVABLE_' || v_case.currency,
         'CHARGEBACK_CLEARING_' || v_case.currency,
         'CHARGEBACK', 'ALIGNED', v_case.provider_case_reference, 'PROVIDER_WEBHOOK', v_caller, p_correlation_id);
    END IF;

    UPDATE financial_schema.chargeback_cases
    SET status = 'ACCEPTED', decision_by = v_caller, decision_at = now(),
        resolution_summary = p_resolution_summary,
        ledger_transaction_reference = v_ledger_ref,
        updated_at = now(), updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = COALESCE(version, 1) + 1
    WHERE id = p_chargeback_id;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'chargeback_accepted',
        'chargeback_id', v_case.id::text,
        'status', 'ACCEPTED',
        'amount', v_case.amount,
        'currency', v_case.currency,
        'ledger_transaction_reference', v_ledger_ref,
        'accounting_recognized', true,
        'funds_moved', true,
        'external_execution', 'PROVIDER_CONFIRMED',
        'settlement_reversed', false,
        'message', 'Chargeback accepted and recognised. No confirmed settlement was reversed.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.decide_chargeback(UUID, VARCHAR, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.decide_chargeback(UUID, VARCHAR, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.decide_chargeback(UUID, VARCHAR, TEXT, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.decide_chargeback(UUID, VARCHAR, TEXT, UUID) TO authenticated;

-- ============================================================
-- SECTION 4: Dispute allocation (D8)
-- ============================================================
DROP FUNCTION IF EXISTS public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID);

CREATE OR REPLACE FUNCTION public.resolve_dispute_financial_outcome(
    p_escrow_id UUID,
    p_outcome VARCHAR,
    p_resolution_summary TEXT DEFAULT NULL::text,
    p_correlation_id UUID DEFAULT NULL::uuid,
    p_refund_amount NUMERIC DEFAULT NULL::numeric,
    p_settlement_amount NUMERIC DEFAULT NULL::numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_caller UUID;
    v_role TEXT;
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_position jsonb;
    v_held NUMERIC(12,2);
    v_refund NUMERIC(12,2);
    v_settlement NUMERIC(12,2);
    v_cases_updated INTEGER := 0;
    v_case RECORD;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may resolve a dispute to a financial outcome';
    END IF;

    IF p_outcome NOT IN ('RELEASE_TO_TRANSPORTER', 'REFUND_TO_SHIPPER', 'SPLIT_SETTLEMENT') THEN
        RAISE EXCEPTION 'INVALID_OUTCOME: % is not a valid dispute resolution outcome', p_outcome;
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found or deleted', p_escrow_id;
    END IF;

    IF v_escrow.state <> 'DISPUTE_HOLD' THEN
        RAISE EXCEPTION 'ESCROW_NOT_IN_DISPUTE_HOLD: escrow % is in state %, only DISPUTE_HOLD can be resolved', p_escrow_id, v_escrow.state;
    END IF;

    v_position := public.escrow_financial_position(p_escrow_id, NULL);
    v_held := GREATEST((v_position->>'held_balance')::NUMERIC(12,2), 0);

    IF p_outcome = 'RELEASE_TO_TRANSPORTER' THEN
        IF p_refund_amount IS NOT NULL AND p_refund_amount <> 0 THEN
            RAISE EXCEPTION 'INVALID_ALLOCATION: RELEASE_TO_TRANSPORTER cannot carry a refund amount';
        END IF;
        v_refund := 0;
        v_settlement := v_held;
    ELSIF p_outcome = 'REFUND_TO_SHIPPER' THEN
        IF p_settlement_amount IS NOT NULL AND p_settlement_amount <> 0 THEN
            RAISE EXCEPTION 'INVALID_ALLOCATION: REFUND_TO_SHIPPER cannot carry a settlement amount';
        END IF;
        v_refund := v_held;
        v_settlement := 0;
    ELSE
        -- D8: explicit, non-zero allocations that reconcile exactly.
        IF p_refund_amount IS NULL OR p_settlement_amount IS NULL THEN
            RAISE EXCEPTION 'EXPLICIT_ALLOCATION_REQUIRED: SPLIT_SETTLEMENT requires explicit refund and settlement amounts';
        END IF;
        IF p_refund_amount <= 0 OR p_settlement_amount <= 0 THEN
            RAISE EXCEPTION 'INVALID_ALLOCATION: SPLIT_SETTLEMENT amounts must both be positive';
        END IF;
        IF ABS((p_refund_amount + p_settlement_amount) - v_held) >= 0.005 THEN
            RAISE EXCEPTION 'ALLOCATION_MISMATCH: refund % + settlement % does not reconcile to held balance %',
                p_refund_amount, p_settlement_amount, v_held;
        END IF;
        v_refund := p_refund_amount;
        v_settlement := p_settlement_amount;
    END IF;

    FOR v_case IN
        SELECT id FROM logistics_schema.dispute_cases
        WHERE related_escrow_id = p_escrow_id AND is_deleted = FALSE
        FOR UPDATE
    LOOP
        UPDATE logistics_schema.dispute_cases
        SET status = 'RESOLVED',
            resolution_outcome = p_outcome,
            decision_maker_id = v_caller,
            decision_timestamp = now(),
            resolution_summary = COALESCE(p_resolution_summary, resolution_summary),
            resolution_refund_amount = v_refund,
            resolution_settlement_amount = v_settlement,
            updated_by = v_caller,
            version = COALESCE(version, 1) + 1,
            correlation_id = COALESCE(p_correlation_id::text, correlation_id)
        WHERE id = v_case.id;

        v_cases_updated := v_cases_updated + 1;
    END LOOP;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'dispute_financial_outcome_recorded',
        'escrow_id', v_escrow.id::text,
        'escrow_state_from', 'DISPUTE_HOLD',
        'escrow_state_to', 'DISPUTE_HOLD',
        'resolution_outcome', p_outcome,
        'decision_maker_id', v_caller::text,
        'dispute_cases_updated', v_cases_updated,
        'held_balance_at_decision', v_held,
        'refund_amount', v_refund,
        'settlement_amount', v_settlement,
        'release_authorised', true,
        'settlement_instruction_required', v_settlement > 0,
        'refund_instruction_required', v_refund > 0,
        'funds_moved', false,
        'external_execution', 'AUTHORISED_PAYMENT_PROVIDER_ONLY',
        'message', 'Financial dispute decision recorded with explicit allocation. The escrow remains on hold until instructions are externally confirmed.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID, NUMERIC, NUMERIC) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID, NUMERIC, NUMERIC) FROM anon;
REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID, NUMERIC, NUMERIC) FROM service_role;
GRANT EXECUTE ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID, NUMERIC, NUMERIC) TO authenticated;

COMMENT ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID, NUMERIC, NUMERIC) IS
  'I-7 WS2: records a dispute financial decision with explicit D8 allocations. Does not move funds or reverse a settlement.';

-- ============================================================
-- SECTION 5: Post-conditions
-- ============================================================
DO $ws2_chargeback_post$
DECLARE
  v_def TEXT;
BEGIN
  SELECT pg_get_functiondef(p.oid) INTO v_def
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'escrow_financial_position';
  IF v_def IS NULL OR v_def NOT LIKE '%chargeback_open%' THEN
    RAISE EXCEPTION '099 POST: escrow_financial_position does not include chargeback holds';
  END IF;
  IF to_regprocedure('public.resolve_dispute_financial_outcome(uuid,varchar,text,uuid)') IS NOT NULL THEN
    RAISE EXCEPTION '099 POST: the implicit-allocation dispute function still exists';
  END IF;
  IF to_regprocedure('public.resolve_dispute_financial_outcome(uuid,varchar,text,uuid,numeric,numeric)') IS NULL THEN
    RAISE EXCEPTION '099 POST: the explicit-allocation dispute function is absent';
  END IF;
  IF has_function_privilege('authenticated', 'public.resolve_dispute_financial_outcome(uuid,varchar,text,uuid,numeric,numeric)', 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION '099 POST: dispute resolution is not executable by authenticated';
  END IF;
  IF has_function_privilege('authenticated', 'public.ingest_chargeback(varchar,varchar,uuid,numeric,varchar,varchar,jsonb,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.decide_chargeback(uuid,varchar,text,uuid)', 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION '099 POST: chargeback RPC grants are not the intended set';
  END IF;
END
$ws2_chargeback_post$;

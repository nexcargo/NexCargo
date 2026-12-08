-- ============================================================================
-- NexCargo Migration 097 - I-7 Workstream 2 Escrow Availability and Refund Authority
--
-- Scope (LA-authorized, I-7 WS2):
--   1. escrow_financial_position(): the single authoritative escrow-level
--      conservation calculation. No client may supply a balance.
--   2. create_refund_request(): escrow-level refundable cap (not per-intent).
--   3. authorize_refund_request(): escrow-level cap plus the funded/recovery split
--      recorded at authorization. Reservation point is authorization.
--   4. execute_settlement(): releasable amount is the held balance net of refunds,
--      other settlement reservations and confirmed refunds. Persists the
--      authoritative instructed amount.
--   5. confirm_settlement_via_webhook(): persists authoritative_amount and asserts
--      the conservation identity after release.
--
-- Conservation identity (see report §3):
--   confirmed_funding = confirmed_settlements
--                     + reserved_settlements
--                     + confirmed_refunds_funded
--                     + reserved_refunds_funded
--                     + held_balance
--   refundable_balance = confirmed_funding - confirmed_refunds_total - reserved_refunds_total
--   recovery obligations cover the refund portion that exceeds held balance.
--
-- The existing per-intent refund balance is replaced. Legacy multi-intent escrows
-- are capped by the actual escrow funding, never by an independent intent sum.
--
-- ROLLBACK: forward-only. Restoring the 089 function bodies is possible only by a
-- new, explicitly authorized migration; do not replay 089.
-- ============================================================================

DO $ws2_availability_pre$
BEGIN
  IF to_regclass('financial_schema.recovery_obligations') IS NULL THEN
    RAISE EXCEPTION '097 PRE: migration 096 has not been applied';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'financial_schema'
      AND table_name = 'refund_instructions'
      AND column_name = 'funded_refund_amount'
  ) THEN
    RAISE EXCEPTION '097 PRE: refund accounting columns are absent';
  END IF;
END
$ws2_availability_pre$;

-- ============================================================
-- SECTION 1: Authoritative escrow financial position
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

    -- Actual confirmed funding is capped by the escrow's own amount. A legacy
    -- escrow with multiple CONFIRMED intents must never create phantom funding.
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

    v_held := v_funding
      - v_executed_settlements
      - v_reserved_settlements
      - v_confirmed_refunds_funded
      - v_reserved_refunds_funded;

    v_refundable := v_funding
      - v_confirmed_refunds_total
      - v_reserved_refunds_total;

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

COMMENT ON FUNCTION public.escrow_financial_position(UUID, UUID) IS
  'I-7 WS2: authoritative escrow-level conservation calculation. Internal/service-role use only; balances are never client-supplied.';

-- ============================================================
-- SECTION 2: create_refund_request - escrow-level cap
-- ============================================================
CREATE OR REPLACE FUNCTION public.create_refund_request(
    p_escrow_id UUID,
    p_payment_intent_id UUID,
    p_refund_type VARCHAR,
    p_amount NUMERIC,
    p_recipient_id UUID,
    p_idempotency_key VARCHAR,
    p_dispute_id UUID DEFAULT NULL::uuid,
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
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_intent financial_schema.payment_intents%ROWTYPE;
    v_dispute logistics_schema.dispute_cases%ROWTYPE;
    v_existing financial_schema.refund_instructions%ROWTYPE;
    v_position jsonb;
    v_refundable NUMERIC(12,2);
    v_id UUID;
    v_reference TEXT;
    v_is_participant BOOLEAN := FALSE;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');

    IF UPPER(COALESCE(p_refund_type, '')) NOT IN ('FULL', 'PARTIAL') THEN
        RAISE EXCEPTION 'INVALID_REFUND_TYPE: % is not a supported refund type', p_refund_type;
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'INVALID_REFUND_AMOUNT: refund amount must be positive';
    END IF;
    IF p_idempotency_key IS NULL OR btrim(p_idempotency_key) = '' OR length(p_idempotency_key) > 128 THEN
        RAISE EXCEPTION 'INVALID_IDEMPOTENCY_KEY: an idempotency key of 1..128 characters is required';
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found', p_escrow_id;
    END IF;
    IF v_escrow.contract_id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: escrow % has no associated contract', p_escrow_id;
    END IF;

    SELECT * INTO v_contract
    FROM logistics_schema.contracts
    WHERE id = v_escrow.contract_id AND is_deleted = FALSE;

    IF v_contract.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: contract % referenced by escrow % not found', v_escrow.contract_id, p_escrow_id;
    END IF;

    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references a missing booking', v_contract.id;
    END IF;

    v_is_participant := COALESCE(v_caller = v_booking.shipper_id OR v_caller = v_booking.transporter_id, FALSE);
    IF NOT v_is_participant AND v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only an escrow participant, ADMIN or SUPER_ADMIN may request a refund';
    END IF;

    SELECT * INTO v_existing
    FROM financial_schema.refund_instructions
    WHERE created_by = v_caller
      AND idempotency_key = p_idempotency_key
      AND is_deleted = FALSE
    FOR UPDATE;

    IF v_existing.id IS NOT NULL THEN
        IF v_existing.escrow_id IS DISTINCT FROM p_escrow_id
           OR v_existing.payment_intent_id IS DISTINCT FROM p_payment_intent_id
           OR v_existing.refund_type IS DISTINCT FROM UPPER(p_refund_type)
           OR v_existing.amount IS DISTINCT FROM p_amount
           OR v_existing.recipient_id IS DISTINCT FROM p_recipient_id
           OR v_existing.dispute_id IS DISTINCT FROM p_dispute_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED: idempotency key belongs to a different refund request';
        END IF;
        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'refund_request_exists',
            'refund_id', v_existing.id::text,
            'refund_reference', v_existing.refund_reference,
            'status', v_existing.status,
            'amount', v_existing.amount,
            'currency', v_existing.currency,
            'funds_moved', FALSE,
            'message', 'Refund request already exists for this idempotency key.'
        );
    END IF;

    SELECT * INTO v_intent
    FROM financial_schema.payment_intents
    WHERE id = p_payment_intent_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_intent.id IS NULL THEN
        RAISE EXCEPTION 'PAYMENT_INTENT_NOT_FOUND: payment intent % not found', p_payment_intent_id;
    END IF;
    IF v_intent.escrow_id IS DISTINCT FROM p_escrow_id THEN
        RAISE EXCEPTION 'PAYMENT_ESCROW_MISMATCH: payment intent % does not belong to escrow %', p_payment_intent_id, p_escrow_id;
    END IF;
    IF v_intent.status <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'ORIGINAL_PAYMENT_NOT_CONFIRMED: payment intent % is in status %; only externally confirmed payments may be refunded',
            p_payment_intent_id, v_intent.status;
    END IF;
    IF UPPER(COALESCE(v_intent.currency, '')) IS DISTINCT FROM UPPER(COALESCE(v_escrow.currency, '')) THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: payment intent currency % does not match escrow currency %',
            v_intent.currency, v_escrow.currency;
    END IF;
    IF p_recipient_id IS DISTINCT FROM v_booking.shipper_id THEN
        RAISE EXCEPTION 'INVALID_REFUND_RECIPIENT: refunds are payable to the booking shipper %', v_booking.shipper_id;
    END IF;

    IF p_dispute_id IS NOT NULL THEN
        SELECT * INTO v_dispute
        FROM logistics_schema.dispute_cases
        WHERE id = p_dispute_id AND is_deleted = FALSE;

        IF v_dispute.id IS NULL THEN
            RAISE EXCEPTION 'DISPUTE_NOT_FOUND: dispute % not found', p_dispute_id;
        END IF;
        IF v_dispute.related_escrow_id IS DISTINCT FROM p_escrow_id THEN
            RAISE EXCEPTION 'DISPUTE_ESCROW_MISMATCH: dispute % does not belong to escrow %', p_dispute_id, p_escrow_id;
        END IF;
        IF v_dispute.status <> 'RESOLVED'
           OR v_dispute.decision_timestamp IS NULL
           OR v_dispute.resolution_outcome NOT IN ('REFUND_TO_SHIPPER', 'SPLIT_SETTLEMENT') THEN
            RAISE EXCEPTION 'DISPUTE_DOES_NOT_SUPPORT_REFUND: dispute % has no recorded decision supporting a refund', p_dispute_id;
        END IF;
        -- D8: an explicitly recorded split amount is binding.
        IF v_dispute.resolution_refund_amount IS NOT NULL
           AND p_amount <> v_dispute.resolution_refund_amount THEN
            RAISE EXCEPTION 'DISPUTE_ALLOCATION_MISMATCH: refund % does not equal the dispute refund allocation %',
                p_amount, v_dispute.resolution_refund_amount;
        END IF;
    END IF;

    v_position := public.escrow_financial_position(p_escrow_id, NULL);
    v_refundable := (v_position->>'refundable_balance')::NUMERIC(12,2);

    IF v_refundable <= 0 THEN
        RAISE EXCEPTION 'REFUNDABLE_BALANCE_EXHAUSTED: escrow % has no remaining refundable balance', p_escrow_id;
    END IF;
    IF p_amount > v_refundable THEN
        RAISE EXCEPTION 'REFUND_EXCEEDS_REFUNDABLE_BALANCE: requested % exceeds escrow refundable balance %',
            p_amount, v_refundable;
    END IF;
    IF UPPER(p_refund_type) = 'FULL' AND p_amount <> v_refundable THEN
        RAISE EXCEPTION 'FULL_REFUND_AMOUNT_MISMATCH: a FULL refund must equal the escrow refundable balance %', v_refundable;
    END IF;

    v_id := gen_random_uuid();
    v_reference := 'RFD-' || v_id::text;

    INSERT INTO financial_schema.refund_instructions (
        id, refund_reference, escrow_id, payment_intent_id, dispute_id,
        refund_type, amount, currency, recipient_id, status, idempotency_key,
        created_by, correlation_id, version, is_deleted
    ) VALUES (
        v_id, v_reference, p_escrow_id, p_payment_intent_id, p_dispute_id,
        UPPER(p_refund_type), p_amount, v_intent.currency, p_recipient_id, 'REQUESTED', p_idempotency_key,
        v_caller, p_correlation_id, 1, FALSE
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'refund_request_created',
        'refund_id', v_id::text,
        'refund_reference', v_reference,
        'escrow_id', p_escrow_id::text,
        'payment_intent_id', p_payment_intent_id::text,
        'status', 'REQUESTED',
        'refund_type', UPPER(p_refund_type),
        'amount', p_amount,
        'currency', v_intent.currency,
        'recipient_id', p_recipient_id::text,
        'remaining_refundable_before', v_refundable,
        'funds_moved', FALSE,
        'external_execution', 'NOT_SUBMITTED',
        'message', 'Refund request recorded. It requires ADMIN or SUPER_ADMIN authorization before any external execution.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) TO authenticated;

-- ============================================================
-- SECTION 3: authorize_refund_request - escrow cap + funded/recovery split
-- ============================================================
CREATE OR REPLACE FUNCTION public.authorize_refund_request(
    p_refund_id UUID,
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
    v_intent financial_schema.payment_intents%ROWTYPE;
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_position jsonb;
    v_refundable NUMERIC(12,2);
    v_held NUMERIC(12,2);
    v_funded NUMERIC(12,2);
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may authorize a refund';
    END IF;

    SELECT * INTO v_refund
    FROM financial_schema.refund_instructions
    WHERE id = p_refund_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_refund.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_NOT_FOUND: refund % not found', p_refund_id;
    END IF;

    IF v_refund.status = 'AUTHORIZED' THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'refund_already_authorized',
            'refund_id', v_refund.id::text,
            'status', v_refund.status,
            'amount', v_refund.amount,
            'funded_refund_amount', v_refund.funded_refund_amount,
            'recovery_refund_amount', GREATEST(v_refund.amount - v_refund.funded_refund_amount, 0),
            'currency', v_refund.currency,
            'funds_moved', FALSE,
            'external_execution', 'AWAITING_EXTERNAL_CONFIRMATION',
            'message', 'Refund already authorized. Returned idempotently.'
        );
    END IF;

    IF v_refund.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status % and cannot be authorized', p_refund_id, v_refund.status;
    END IF;

    SELECT * INTO v_intent
    FROM financial_schema.payment_intents
    WHERE id = v_refund.payment_intent_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_intent.id IS NULL OR v_intent.status <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'ORIGINAL_PAYMENT_NOT_CONFIRMED: refund % references a payment that is not externally confirmed', p_refund_id;
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = v_refund.escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % for refund % not found', v_refund.escrow_id, p_refund_id;
    END IF;
    IF v_intent.escrow_id IS DISTINCT FROM v_escrow.id THEN
        RAISE EXCEPTION 'PAYMENT_ESCROW_MISMATCH: payment intent % does not belong to escrow %', v_intent.id, v_escrow.id;
    END IF;
    IF UPPER(COALESCE(v_intent.currency, '')) IS DISTINCT FROM UPPER(COALESCE(v_escrow.currency, '')) THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: refund currency % does not match escrow currency %', v_intent.currency, v_escrow.currency;
    END IF;

    SELECT * INTO v_contract
    FROM logistics_schema.contracts
    WHERE id = v_escrow.contract_id AND is_deleted = FALSE;

    IF v_contract.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: escrow % has no contract', v_escrow.id;
    END IF;

    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references a missing booking', v_contract.id;
    END IF;
    IF v_refund.recipient_id IS DISTINCT FROM v_booking.shipper_id THEN
        RAISE EXCEPTION 'INVALID_REFUND_RECIPIENT: refund % is not payable to the booking shipper', p_refund_id;
    END IF;

    -- The refund being authorized is still REQUESTED, so it is not part of the
    -- reservation totals. Concurrent authorization is serialized by the escrow
    -- and refund row locks.
    v_position := public.escrow_financial_position(v_refund.escrow_id, NULL);
    v_refundable := (v_position->>'refundable_balance')::NUMERIC(12,2);
    v_held := (v_position->>'held_balance')::NUMERIC(12,2);

    IF v_refund.amount > v_refundable THEN
        RAISE EXCEPTION 'REFUND_EXCEEDS_REFUNDABLE_BALANCE: authorized amount % exceeds escrow refundable balance %',
            v_refund.amount, v_refundable;
    END IF;
    IF v_refund.refund_type = 'FULL' AND v_refund.amount <> v_refundable THEN
        RAISE EXCEPTION 'FULL_REFUND_AMOUNT_MISMATCH: a FULL refund must equal the escrow refundable balance %', v_refundable;
    END IF;

    -- D6: the refund draws on held balance first; any excess becomes a recovery
    -- obligation at confirmation. The funded portion is reserved now so a
    -- concurrent settlement cannot consume the same value.
    v_funded := LEAST(v_refund.amount, GREATEST(v_held, 0));

    UPDATE financial_schema.refund_instructions
    SET status = 'AUTHORIZED',
        funded_refund_amount = v_funded,
        authorized_by = v_caller,
        authorized_at = now(),
        updated_at = now(),
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = COALESCE(version, 1) + 1
    WHERE id = p_refund_id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'refund_authorized',
        'refund_id', p_refund_id::text,
        'refund_reference', v_refund.refund_reference,
        'status', 'AUTHORIZED',
        'authorized_by', v_caller::text,
        'amount', v_refund.amount,
        'funded_refund_amount', v_funded,
        'recovery_refund_amount', v_refund.amount - v_funded,
        'currency', v_refund.currency,
        'remaining_refundable_after', v_refundable - v_refund.amount,
        'funds_moved', FALSE,
        'external_execution', 'AWAITING_EXTERNAL_CONFIRMATION',
        'message', 'Refund authorized. No funds have moved; external execution and confirmation remain separate.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.authorize_refund_request(UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.authorize_refund_request(UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.authorize_refund_request(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.authorize_refund_request(UUID, UUID) TO authenticated;

-- ============================================================
-- SECTION 4: execute_settlement - refund-aware releasable amount
-- ============================================================
CREATE OR REPLACE FUNCTION public.execute_settlement(
    p_settlement_id UUID,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','public' AS $function$
DECLARE
    v_settlement financial_schema.settlement_requests%ROWTYPE;
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_fee_config financial_schema.platform_fee_config%ROWTYPE;
    v_platform_fee DECIMAL(12,2);
    v_transporter_payout DECIMAL(12,2);
    v_caller UUID;
    v_shipper_id UUID;
    v_transporter_id UUID;
    v_authoritative_amount DECIMAL(12,2);
    v_remaining DECIMAL(12,2);
    v_position jsonb;
    v_txn_ref TEXT;
    v_instruction_ref TEXT;
    v_new_version INTEGER;
    v_ledger_entries INTEGER := 0;
    v_existing_ledger INTEGER := 0;
    v_role TEXT;
    v_escrow_state_after VARCHAR;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE id = p_settlement_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_settlement.id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_FOUND: settlement request % not found', p_settlement_id;
    END IF;

    IF v_settlement.settlement_type = 'REFUND' THEN
        RAISE EXCEPTION 'REFUND_NOT_SETTLEMENT: settlement request % has type REFUND; use the dedicated refund workflow', p_settlement_id;
    END IF;

    IF v_settlement.approval_status = 'EXECUTED' THEN
        SELECT state INTO v_escrow_state_after
        FROM financial_schema.escrow_records
        WHERE id = v_settlement.escrow_id AND is_deleted = FALSE;

        RETURN jsonb_build_object(
            'success', true,
            'action', 'settlement_already_executed',
            'settlement_id', v_settlement.id::text,
            'escrow_id', v_settlement.escrow_id::text,
            'instruction_reference', v_settlement.bank_execution_reference,
            'funds_moved', true,
            'external_execution', 'PROVIDER_CONFIRMED',
            'escrow_state_after', v_escrow_state_after,
            'message', 'Settlement already executed and externally confirmed. Returned idempotently.'
        );
    END IF;

    IF v_settlement.approval_status = 'APPROVED'
       AND v_settlement.bank_execution_reference IS NOT NULL THEN
        SELECT state INTO v_escrow_state_after
        FROM financial_schema.escrow_records
        WHERE id = v_settlement.escrow_id AND is_deleted = FALSE;

        RETURN jsonb_build_object(
            'success', true,
            'action', 'settlement_instruction_already_issued',
            'settlement_id', v_settlement.id::text,
            'escrow_id', v_settlement.escrow_id::text,
            'instruction_reference', v_settlement.bank_execution_reference,
            'funds_moved', false,
            'external_execution', 'AWAITING_AUTHORISED_PROVIDER_CONFIRMATION',
            'awaiting_confirmation', true,
            'escrow_state_after', v_escrow_state_after,
            'message', 'Settlement instruction already issued. Awaiting external confirmation.'
        );
    END IF;

    IF v_settlement.approval_status <> 'APPROVED' THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_APPROVED: settlement request % is in status %, must be APPROVED before instruction',
            p_settlement_id, v_settlement.approval_status;
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = v_settlement.escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found', v_settlement.escrow_id;
    END IF;

    IF v_escrow.contract_id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: settlement request % references escrow % with no contract',
            v_settlement.id, v_escrow.id;
    END IF;

    SELECT * INTO v_contract
    FROM logistics_schema.contracts
    WHERE id = v_escrow.contract_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_contract.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: settlement request % references escrow % but no contract exists',
            v_settlement.id, v_escrow.id;
    END IF;

    IF v_contract.acceptance_status <> 'COMPLETED' THEN
        RAISE EXCEPTION 'CONTRACT_NOT_COMPLETED: settlement instruction requires contracts.acceptance_status = COMPLETED, got % for settlement %',
            v_contract.acceptance_status, v_settlement.id;
    END IF;

    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references booking % that does not exist',
            v_contract.id, v_contract.booking_id;
    END IF;

    v_shipper_id := v_booking.shipper_id;
    v_transporter_id := v_booking.transporter_id;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');
    IF NOT COALESCE(
           v_caller = v_shipper_id
        OR v_role IN ('ADMIN', 'SUPER_ADMIN'),
        FALSE) THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorized to instruct settlement %', p_settlement_id;
    END IF;

    IF v_escrow.state NOT IN ('FUNDS_LOCKED', 'RELEASE_ELIGIBLE', 'PARTIAL_RELEASE', 'DISPUTE_HOLD') THEN
        RAISE EXCEPTION 'ESCROW_NOT_RELEASABLE: escrow % is in state %, settlement requires FUNDS_LOCKED, RELEASE_ELIGIBLE, PARTIAL_RELEASE or DISPUTE_HOLD',
            v_escrow.id, v_escrow.state;
    END IF;

    IF v_escrow.state = 'DISPUTE_HOLD' AND NOT EXISTS (
        SELECT 1 FROM logistics_schema.dispute_cases
        WHERE related_escrow_id = v_escrow.id
          AND is_deleted = FALSE
          AND status = 'RESOLVED'
          AND resolution_outcome IS NOT NULL
          AND decision_timestamp IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'DISPUTE_NOT_DECIDED: escrow % is on hold without a recorded financial decision', v_escrow.id;
    END IF;

    -- I-7 WS2: the releasable amount is the held balance from the authoritative
    -- position, excluding this settlement's own reservation. Confirmed and
    -- reserved refunds are already deducted, so settlement and refund can never
    -- consume the same value.
    v_position := public.escrow_financial_position(v_escrow.id, p_settlement_id);
    v_remaining := (v_position->>'held_balance')::DECIMAL(12,2);

    IF v_remaining IS NULL OR v_remaining <= 0 THEN
        RAISE EXCEPTION 'ESCROW_FULLY_RELEASED: escrow % has no remaining settleable balance', v_escrow.id;
    END IF;

    IF v_settlement.settlement_type = 'FULL' THEN
        v_authoritative_amount := v_remaining;
    ELSE
        IF v_settlement.settlement_amount > v_remaining THEN
            RAISE EXCEPTION 'SETTLEMENT_EXCEEDS_ESCROW: requested % exceeds remaining settleable balance %',
                v_settlement.settlement_amount, v_remaining;
        END IF;
        v_authoritative_amount := v_settlement.settlement_amount;
    END IF;

    IF v_authoritative_amount IS NULL OR v_authoritative_amount <= 0 THEN
        RAISE EXCEPTION 'INVALID_SETTLEMENT_AMOUNT: authoritative amount must be positive';
    END IF;

    SELECT * INTO v_fee_config
    FROM financial_schema.platform_fee_config
    WHERE key = 'default_platform_fee' AND is_deleted = FALSE
    ORDER BY effective_from DESC
    LIMIT 1;

    v_platform_fee := ROUND(v_authoritative_amount * COALESCE(v_fee_config.fee_percentage, 5.00) / 100, 2);
    v_transporter_payout := v_authoritative_amount - v_platform_fee;

    IF v_transporter_payout < 0 THEN
        RAISE EXCEPTION 'NEGATIVE_PAYOUT: calculated payout is negative after fees';
    END IF;

    v_instruction_ref := 'STL-INSTR-' || p_settlement_id::text;
    v_txn_ref := 'TXN-STL-INSTR-' || p_settlement_id::text;

    SELECT COUNT(*) INTO v_existing_ledger
    FROM financial_schema.financial_ledger_entries
    WHERE transaction_reference = v_txn_ref AND is_deleted = FALSE;

    IF v_existing_ledger = 0 THEN
        IF v_platform_fee > 0 THEN
            INSERT INTO financial_schema.financial_ledger_entries (
                transaction_reference, entry_sequence, debit_credit_type,
                amount, currency, source, destination, entry_type,
                reconciliation_status, created_by, correlation_id
            ) VALUES
            (v_txn_ref, 1, 'DEBIT', v_platform_fee, v_escrow.currency,
             'AVAILABLE_FUNDS_' || v_escrow.id::text, 'PLATFORM_FEE_ACCOUNT', 'FEE',
             'PENDING', v_caller, p_correlation_id),
            (v_txn_ref, 2, 'CREDIT', v_platform_fee, v_escrow.currency,
             'PLATFORM_FEE_ACCOUNT', 'PLATFORM_REVENUE_' || v_escrow.currency, 'FEE',
             'PENDING', v_caller, p_correlation_id);
            v_ledger_entries := v_ledger_entries + 2;
        END IF;

        IF v_transporter_payout > 0 THEN
            INSERT INTO financial_schema.financial_ledger_entries (
                transaction_reference, entry_sequence, debit_credit_type,
                amount, currency, source, destination, entry_type,
                reconciliation_status, created_by, correlation_id
            ) VALUES
            (v_txn_ref, 3, 'DEBIT', v_transporter_payout, v_escrow.currency,
             'AVAILABLE_FUNDS_' || v_escrow.id::text, 'TRANSPORTER_PAYABLE_' || v_escrow.id::text, 'SETTLEMENT',
             'PENDING', v_caller, p_correlation_id),
            (v_txn_ref, 4, 'CREDIT', v_transporter_payout, v_escrow.currency,
             'TRANSPORTER_PAYABLE_' || v_escrow.id::text, 'EXTERNAL_SETTLEMENT_' || v_escrow.currency, 'SETTLEMENT',
             'PENDING', v_caller, p_correlation_id);
            v_ledger_entries := v_ledger_entries + 2;
        END IF;
    ELSE
        v_ledger_entries := v_existing_ledger;
    END IF;

    IF v_escrow.state = 'FUNDS_LOCKED' THEN
        PERFORM public.advance_escrow_state(v_escrow.id, 'RELEASE_ELIGIBLE', p_correlation_id);
        v_escrow_state_after := 'RELEASE_ELIGIBLE';
    ELSE
        v_escrow_state_after := v_escrow.state;
    END IF;

    v_new_version := COALESCE(v_settlement.version, 1) + 1;
    UPDATE financial_schema.settlement_requests
    SET bank_execution_reference = v_instruction_ref,
        authoritative_amount = v_authoritative_amount,
        updated_at = now(),
        version = v_new_version,
        updated_by = v_caller
    WHERE id = p_settlement_id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'settlement_instruction_issued',
        'settlement_id', v_settlement.id::text,
        'escrow_id', v_escrow.id::text,
        'contract_id', v_contract.id::text,
        'shipper_id', COALESCE(v_shipper_id::text, ''),
        'recipient_id', COALESCE(v_transporter_id::text, ''),
        'authoritative_amount', v_authoritative_amount,
        'remaining_balance_before', v_remaining,
        'platform_fee', v_platform_fee,
        'transporter_payout', v_transporter_payout,
        'currency', v_escrow.currency,
        'fee_percentage', COALESCE(v_fee_config.fee_percentage, 5.00),
        'escrow_state_after', v_escrow_state_after,
        'instruction_reference', v_instruction_ref,
        'transaction_reference', v_txn_ref,
        'ledger_entries_created', v_ledger_entries,
        'ledger_status', 'PENDING',
        'funds_moved', false,
        'external_execution', 'AWAITING_AUTHORISED_PROVIDER_CONFIRMATION',
        'awaiting_confirmation', true,
        'message', 'Settlement instruction issued. Awaiting authoritative provider confirmation before funds are treated as released.'
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) TO authenticated;

-- ============================================================
-- SECTION 5: confirm_settlement_via_webhook - persist authoritative amount
-- ============================================================
CREATE OR REPLACE FUNCTION public.confirm_settlement_via_webhook(
    p_settlement_id UUID,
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
    v_settlement financial_schema.settlement_requests%ROWTYPE;
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_caller UUID;
    v_status VARCHAR;
    v_provider_ref VARCHAR;
    v_target_state VARCHAR;
    v_authoritative_amount DECIMAL(12,2);
    v_ledger_count INTEGER;
    v_aligned_count INTEGER;
    v_balance DECIMAL(12,2);
    v_new_version INTEGER;
    v_position jsonb;
BEGIN
    v_caller := auth.uid();
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: settlement confirmation requires the trusted service_role webhook ingress';
    END IF;

    v_status := UPPER(COALESCE(p_callback_status, ''));
    v_provider_ref := btrim(COALESCE(p_provider_reference, ''));

    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE id = p_settlement_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_settlement.id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_FOUND: settlement request % not found', p_settlement_id;
    END IF;

    IF v_settlement.settlement_type = 'REFUND' THEN
        RAISE EXCEPTION 'REFUND_NOT_SETTLEMENT: settlement request % has type REFUND; refunds cannot be confirmed through the settlement path', p_settlement_id;
    END IF;

    IF v_provider_ref = '' OR length(v_provider_ref) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_REFERENCE: a provider reference of 1..255 characters is required';
    END IF;

    IF v_settlement.approval_status = 'EXECUTED' THEN
        IF v_settlement.bank_execution_reference IS DISTINCT FROM v_provider_ref THEN
            RAISE EXCEPTION 'PROVIDER_REFERENCE_MISMATCH: settlement % is bound to instruction %, not %',
                p_settlement_id, v_settlement.bank_execution_reference, v_provider_ref;
        END IF;
        IF v_status IN ('FAILED', 'CANCELLED', 'REJECTED') THEN
            RETURN jsonb_build_object(
                'success', true,
                'action', 'ignored_failure_after_execution',
                'settlement_id', v_settlement.id::text,
                'escrow_id', v_settlement.escrow_id::text,
                'provider_reference', v_provider_ref,
                'funds_moved', true,
                'external_execution', 'PROVIDER_CONFIRMED',
                'message', 'Settlement already confirmed; later failure callback ignored.'
            );
        END IF;
        RETURN jsonb_build_object(
            'success', true,
            'action', 'settlement_already_executed',
            'settlement_id', v_settlement.id::text,
            'escrow_id', v_settlement.escrow_id::text,
            'provider_reference', v_provider_ref,
            'funds_moved', true,
            'external_execution', 'PROVIDER_CONFIRMED',
            'message', 'Settlement already executed and confirmed. Idempotent replay.'
        );
    END IF;

    IF v_settlement.bank_execution_reference IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_INSTRUCTED: settlement % has no issued instruction', p_settlement_id;
    END IF;
    IF v_settlement.bank_execution_reference IS DISTINCT FROM v_provider_ref THEN
        RAISE EXCEPTION 'PROVIDER_REFERENCE_MISMATCH: settlement % is bound to instruction %, not %',
            p_settlement_id, v_settlement.bank_execution_reference, v_provider_ref;
    END IF;
    IF v_settlement.approval_status NOT IN ('APPROVED', 'FAILED') THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_INSTRUCTED: settlement % is in status %', p_settlement_id, v_settlement.approval_status;
    END IF;

    IF v_status IN ('FAILED', 'CANCELLED', 'REJECTED') THEN
        v_new_version := COALESCE(v_settlement.version, 1) + 1;
        UPDATE financial_schema.settlement_requests
        SET approval_status = 'FAILED',
            failure_reason = left(COALESCE(NULLIF(v_status, ''), 'Provider reported failure'), 500),
            retry_count = COALESCE(retry_count, 0) + 1,
            updated_at = now(),
            version = v_new_version,
            updated_by = v_caller
        WHERE id = p_settlement_id AND is_deleted = FALSE;

        RETURN jsonb_build_object(
            'success', true,
            'action', 'settlement_confirmation_failed',
            'settlement_id', v_settlement.id::text,
            'escrow_id', v_settlement.escrow_id::text,
            'provider_reference', v_provider_ref,
            'funds_moved', false,
            'external_execution', 'AWAITING_AUTHORISED_PROVIDER_CONFIRMATION',
            'message', 'Provider reported settlement failure. No funds are treated as released.'
        );
    END IF;

    IF v_status NOT IN ('COMPLETED', 'CONFIRMED', 'SUCCESS', 'EXECUTED') THEN
        RAISE EXCEPTION 'INVALID_CALLBACK_STATUS: % is not a valid settlement callback status', p_callback_status;
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = v_settlement.escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % for settlement % not found', v_settlement.escrow_id, p_settlement_id;
    END IF;

    IF v_escrow.contract_id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: escrow % has no contract', v_escrow.id;
    END IF;

    SELECT * INTO v_contract
    FROM logistics_schema.contracts
    WHERE id = v_escrow.contract_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_contract.id IS NULL OR v_contract.acceptance_status <> 'COMPLETED' THEN
        RAISE EXCEPTION 'CONTRACT_NOT_COMPLETED: settlement confirmation requires a COMPLETED contract for escrow %', v_escrow.id;
    END IF;

    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references booking % that does not exist',
            v_contract.id, v_contract.booking_id;
    END IF;

    IF v_escrow.state NOT IN ('RELEASE_ELIGIBLE', 'PARTIAL_RELEASE', 'DISPUTE_HOLD') THEN
        RAISE EXCEPTION 'ESCROW_NOT_AWAITING_RELEASE: escrow % is in state %, expected RELEASE_ELIGIBLE, PARTIAL_RELEASE or DISPUTE_HOLD',
            v_escrow.id, v_escrow.state;
    END IF;

    SELECT COUNT(*) INTO v_ledger_count
    FROM financial_schema.financial_ledger_entries
    WHERE transaction_reference = 'TXN-STL-INSTR-' || p_settlement_id::text
      AND is_deleted = FALSE;

    IF v_ledger_count = 0 THEN
        RAISE EXCEPTION 'INSTRUCTION_LEDGER_MISSING: settlement % has no instruction ledger entries', p_settlement_id;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_authoritative_amount
    FROM financial_schema.financial_ledger_entries
    WHERE transaction_reference = 'TXN-STL-INSTR-' || p_settlement_id::text
      AND debit_credit_type = 'DEBIT'
      AND is_deleted = FALSE;

    IF p_confirmed_amount IS NULL
       OR v_authoritative_amount IS NULL
       OR abs(p_confirmed_amount - v_authoritative_amount) >= 0.005 THEN
        RAISE EXCEPTION 'CONFIRMED_AMOUNT_MISMATCH: provider confirmed % but instruction authorises %',
            p_confirmed_amount, v_authoritative_amount;
    END IF;

    IF UPPER(COALESCE(p_confirmed_currency, '')) IS DISTINCT FROM UPPER(COALESCE(v_escrow.currency, '')) THEN
        RAISE EXCEPTION 'CONFIRMED_CURRENCY_MISMATCH: provider confirmed % but escrow currency is %',
            p_confirmed_currency, v_escrow.currency;
    END IF;

    IF v_booking.transporter_id IS NULL OR p_recipient_id IS DISTINCT FROM v_booking.transporter_id THEN
        RAISE EXCEPTION 'CONFIRMED_RECIPIENT_MISMATCH: provider recipient % does not match the contract transporter %',
            p_recipient_id, v_booking.transporter_id;
    END IF;

    IF (SELECT COALESCE(SUM(CASE WHEN debit_credit_type = 'DEBIT' THEN amount ELSE -amount END), 0)
        FROM financial_schema.financial_ledger_entries
        WHERE transaction_reference = 'TXN-STL-INSTR-' || p_settlement_id::text
          AND is_deleted = FALSE) <> 0 THEN
        RAISE EXCEPTION 'INSTRUCTION_LEDGER_UNBALANCED: settlement % instruction ledger is not balanced', p_settlement_id;
    END IF;

    v_target_state := CASE
        WHEN v_settlement.settlement_type = 'MILESTONE' THEN 'PARTIAL_RELEASE'
        ELSE 'RELEASED'
    END;

    UPDATE financial_schema.financial_ledger_entries
    SET reconciliation_status = 'ALIGNED',
        external_ledger_reference = v_provider_ref,
        updated_at = now(),
        updated_by = v_caller,
        version = COALESCE(version, 1) + 1
    WHERE transaction_reference = 'TXN-STL-INSTR-' || p_settlement_id::text
      AND is_deleted = FALSE;
    GET DIAGNOSTICS v_aligned_count = ROW_COUNT;

    IF v_aligned_count <> v_ledger_count THEN
        RAISE EXCEPTION 'CONFIRMATION_PARTIAL_WRITE: expected % instruction entries, updated %',
            v_ledger_count, v_aligned_count;
    END IF;

    v_new_version := COALESCE(v_settlement.version, 1) + 1;
    UPDATE financial_schema.settlement_requests
    SET approval_status = 'EXECUTED',
        authoritative_amount = v_authoritative_amount,
        failure_reason = NULL,
        updated_at = now(),
        version = v_new_version,
        updated_by = v_caller
    WHERE id = p_settlement_id AND is_deleted = FALSE;

    UPDATE financial_schema.escrow_records
    SET state = v_target_state,
        external_transaction_ref = v_provider_ref,
        bank_confirmation_status = 'CONFIRMED',
        updated_at = now(),
        version = COALESCE(version, 1) + 1,
        updated_by = COALESCE(v_caller, updated_by),
        correlation_id = COALESCE(p_correlation_id, correlation_id)
    WHERE id = v_escrow.id AND is_deleted = FALSE;

    IF (SELECT approval_status FROM financial_schema.settlement_requests WHERE id = p_settlement_id) <> 'EXECUTED' THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: settlement % is not EXECUTED', p_settlement_id;
    END IF;
    IF (SELECT state FROM financial_schema.escrow_records WHERE id = v_escrow.id) IS DISTINCT FROM v_target_state THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: escrow % did not reach %', v_escrow.id, v_target_state;
    END IF;
    IF EXISTS (
        SELECT 1 FROM financial_schema.financial_ledger_entries
        WHERE transaction_reference = 'TXN-STL-INSTR-' || p_settlement_id::text
          AND is_deleted = FALSE
          AND reconciliation_status <> 'ALIGNED'
    ) THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: settlement % has unaligned instruction entries', p_settlement_id;
    END IF;

    SELECT COALESCE(SUM(CASE WHEN debit_credit_type = 'DEBIT' THEN amount ELSE -amount END), 0)
    INTO v_balance
    FROM financial_schema.financial_ledger_entries
    WHERE transaction_reference = 'TXN-STL-INSTR-' || p_settlement_id::text
      AND is_deleted = FALSE;

    IF v_balance <> 0 THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: confirmed ledger for settlement % is not balanced', p_settlement_id;
    END IF;

    v_position := public.escrow_financial_position(v_escrow.id, NULL);

    RETURN jsonb_build_object(
        'success', true,
        'action', 'settlement_confirmed_and_completed',
        'settlement_id', v_settlement.id::text,
        'escrow_id', v_escrow.id::text,
        'contract_id', v_contract.id::text,
        'shipper_id', COALESCE(v_booking.shipper_id::text, ''),
        'recipient_id', COALESCE(v_booking.transporter_id::text, ''),
        'authoritative_amount', v_authoritative_amount,
        'currency', v_escrow.currency,
        'provider_reference', v_provider_ref,
        'escrow_state_after', v_target_state,
        'ledger_entries_confirmed', v_aligned_count,
        'held_balance_after', (v_position->>'held_balance')::NUMERIC,
        'funds_moved', true,
        'external_execution', 'PROVIDER_CONFIRMED',
        'message', 'Settlement externally confirmed. Escrow released and ledger movements aligned.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.confirm_settlement_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.confirm_settlement_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.confirm_settlement_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_settlement_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) TO service_role;

-- ============================================================
-- SECTION 6: Post-conditions
-- ============================================================
DO $ws2_availability_post$
DECLARE
  v_def TEXT;
BEGIN
  IF to_regprocedure('public.escrow_financial_position(uuid,uuid)') IS NULL THEN
    RAISE EXCEPTION '097 POST: escrow_financial_position is absent';
  END IF;
  SELECT pg_get_functiondef(p.oid) INTO v_def
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'escrow_financial_position';
  IF v_def IS NULL OR v_def NOT LIKE '%refundable_balance%' THEN
    RAISE EXCEPTION '097 POST: escrow_financial_position is not the WS2 implementation';
  END IF;
  IF has_function_privilege('authenticated', 'public.escrow_financial_position(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.escrow_financial_position(uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '097 POST: escrow_financial_position is executable by a client role';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.escrow_financial_position(uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '097 POST: escrow_financial_position is not executable by service_role';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN ('create_refund_request','authorize_refund_request','execute_settlement','confirm_settlement_via_webhook')
      AND NOT (p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public'])
  ) THEN
    RAISE EXCEPTION '097 POST: a rewritten financial RPC is not SECDEF with a pinned search_path';
  END IF;
END
$ws2_availability_post$;

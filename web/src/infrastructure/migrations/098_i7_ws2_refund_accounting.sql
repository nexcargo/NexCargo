-- ============================================================================
-- NexCargo Migration 098 - I-7 Workstream 2 Refund Accounting and Recovery
--
-- Scope (LA-authorized, I-7 WS2):
--   1. confirm_refund_via_webhook(): external confirmation now performs the
--      accounting recognition ATOMICALLY in the same transaction:
--        - funded portion  : DEBIT AVAILABLE_FUNDS / CREDIT EXTERNAL_REFUND_CLEARING
--        - recovery portion: DEBIT REFUND_RECEIVABLE / CREDIT EXTERNAL_REFUND_CLEARING
--        - commission rev. : DEBIT COMMISSION_REVERSAL / CREDIT EXTERNAL_REFUND_CLEARING
--      The three components sum exactly to the refund amount.
--   2. D1 proportional commission reversal on the post-settlement portion only.
--      Deterministic, cumulative and capped at recognised commission.
--   3. D6 recovery obligation recognised for the unfunded post-settlement portion.
--      A recovery obligation is not recovered funds.
--   4. record_recovery_receipt(): service_role-only, externally evidenced recovery.
--      This is the only path that moves an obligation to recovered.
--   5. D7 status effects: fully refunded intent becomes REFUNDED; a fully refunded
--      escrow with no settlement activity becomes ESCROW_CLOSED.
--
-- No ledger entry is created at request, authorization, preparation, submission or
-- acceptance. Only this external confirmation creates refund accounting.
--
-- ROLLBACK: forward-only. Restoring the 094 confirmation body requires a new,
-- explicitly authorized migration.
-- ============================================================================

DO $ws2_refund_pre$
BEGIN
  IF to_regclass('financial_schema.recovery_obligations') IS NULL THEN
    RAISE EXCEPTION '098 PRE: migration 096 has not been applied';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'financial_schema'
      AND table_name = 'refund_instructions'
      AND column_name = 'commission_reversal_amount'
  ) THEN
    RAISE EXCEPTION '098 PRE: migration 096 refund accounting columns are absent';
  END IF;
END
$ws2_refund_pre$;

-- ============================================================
-- SECTION 1: confirm_refund_via_webhook - atomic recognition
-- ============================================================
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
    v_funded NUMERIC(12,2);
    v_post NUMERIC(12,2);
    v_commission NUMERIC(12,2) := 0;
    v_recovery NUMERIC(12,2);
    v_total_settled NUMERIC(12,2);
    v_recognised_commission NUMERIC(12,2);
    v_prior_reversals NUMERIC(12,2);
    v_prior_post NUMERIC(12,2);
    v_cumulative_post NUMERIC(12,2);
    v_target_cumulative NUMERIC(12,2);
    v_settlement_id UUID;
    v_position jsonb;
    v_held NUMERIC(12,2);
    v_intent_refunded NUMERIC(12,2);
    v_intent_total NUMERIC(12,2);
    v_ledger_ref TEXT;
    v_refundable_after NUMERIC(12,2);
    v_held_after NUMERIC(12,2);
    v_settled_after NUMERIC(12,2);
    v_reserved_settlements_after NUMERIC(12,2);
    v_state VARCHAR;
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

    -- Idempotent replay: recognition is complete. Never create a second ledger pair.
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
            'accounting_status', v_refund.accounting_status,
            'accounting_recognized', v_refund.accounting_status = 'RECOGNIZED',
            'ledger_transaction_reference', v_refund.ledger_transaction_reference,
            'funded_refund_amount', v_refund.funded_refund_amount,
            'commission_reversal_amount', v_refund.commission_reversal_amount,
            'recovery_refund_amount', v_refund.recovery_refund_amount,
            'message', 'Refund already confirmed. Idempotent replay; no duplicate accounting.'
        );
    END IF;

    IF v_instruction.status <> 'ACCEPTED' THEN
        RAISE EXCEPTION 'REFUND_INSTRUCTION_NOT_ACCEPTED: refund instruction % is in status %, must be ACCEPTED for confirmation', p_instruction_id, v_instruction.status;
    END IF;

    IF v_refund.status <> 'AWAITING_EXTERNAL_CONFIRMATION' THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status %, must be AWAITING_EXTERNAL_CONFIRMATION for confirmation', v_instruction.refund_id, v_refund.status;
    END IF;

    -- Explicit provider failure: no funds are treated as refunded, no accounting.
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
            accounting_status = 'NOT_APPLICABLE',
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

    v_position := public.escrow_financial_position(v_refund.escrow_id, NULL);
    v_held := (v_position->>'held_balance')::NUMERIC(12,2);

    -- Funded portion was reserved at authorization. For a pre-097 authorized
    -- refund the split defaults to 0; derive it once from the current held
    -- balance so historical authorised refunds remain recognisable.
    v_funded := v_refund.funded_refund_amount;
    IF (v_funded IS NULL OR v_funded = 0) AND v_refund.amount > 0 THEN
        v_funded := LEAST(v_refund.amount, GREATEST(v_held, 0));
    END IF;
    IF v_funded > v_refund.amount THEN
        v_funded := v_refund.amount;
    END IF;
    v_post := v_refund.amount - v_funded;

    -- D1: proportional reversal of commission actually recognised on EXECUTED
    -- settlements of this escrow, on the post-settlement portion only.
    SELECT COALESCE(SUM(COALESCE(s.authoritative_amount, s.settlement_amount)), 0) INTO v_total_settled
    FROM financial_schema.settlement_requests s
    WHERE s.escrow_id = v_refund.escrow_id
      AND s.approval_status = 'EXECUTED'
      AND s.is_deleted = FALSE;

    SELECT COALESCE(SUM(e.amount), 0) INTO v_recognised_commission
    FROM financial_schema.financial_ledger_entries e
    JOIN financial_schema.settlement_requests s
      ON e.transaction_reference = 'TXN-STL-INSTR-' || s.id::text
    WHERE s.escrow_id = v_refund.escrow_id
      AND s.approval_status = 'EXECUTED'
      AND e.entry_type = 'FEE'
      AND e.debit_credit_type = 'DEBIT'
      AND e.reconciliation_status = 'ALIGNED'
      AND e.is_deleted = FALSE;

    SELECT
      COALESCE(SUM(commission_reversal_amount), 0),
      COALESCE(SUM(amount - funded_refund_amount), 0)
    INTO v_prior_reversals, v_prior_post
    FROM financial_schema.refund_instructions
    WHERE escrow_id = v_refund.escrow_id
      AND status = 'CONFIRMED'
      AND accounting_status = 'RECOGNIZED'
      AND id <> v_refund.id
      AND is_deleted = FALSE;

    IF v_post > 0 AND v_total_settled > 0 AND v_recognised_commission > 0 THEN
      v_cumulative_post := v_prior_post + v_post;
      v_target_cumulative := LEAST(
        v_recognised_commission,
        ROUND(v_recognised_commission * v_cumulative_post / v_total_settled, 2)
      );
      v_commission := GREATEST(0, LEAST(v_post, v_target_cumulative - v_prior_reversals));
    END IF;

    v_recovery := v_post - v_commission;
    IF v_recovery < 0 THEN
      v_recovery := 0;
    END IF;

    IF v_post > 0 THEN
      SELECT s.id INTO v_settlement_id
      FROM financial_schema.settlement_requests s
      WHERE s.escrow_id = v_refund.escrow_id
        AND s.approval_status = 'EXECUTED'
        AND s.is_deleted = FALSE
      ORDER BY s.updated_at DESC, s.created_at DESC
      LIMIT 1;
    END IF;

    v_ledger_ref := 'TXN-REFUND-' || v_refund.id::text;

    -- Funded refund reduces the escrow mirror.
    IF v_funded > 0 THEN
      INSERT INTO financial_schema.financial_ledger_entries (
        transaction_reference, entry_sequence, debit_credit_type, amount, currency,
        source, destination, entry_type, reconciliation_status,
        external_ledger_reference, external_evidence_type, created_by, correlation_id
      ) VALUES
      (v_ledger_ref, 1, 'DEBIT', v_funded, v_refund.currency,
       'AVAILABLE_FUNDS_' || v_refund.escrow_id::text,
       'EXTERNAL_REFUND_CLEARING_' || v_refund.currency,
       'REFUND', 'ALIGNED', v_provider_ref, 'PROVIDER_WEBHOOK', v_caller, p_correlation_id),
      (v_ledger_ref, 2, 'CREDIT', v_funded, v_refund.currency,
       'AVAILABLE_FUNDS_' || v_refund.escrow_id::text,
       'EXTERNAL_REFUND_CLEARING_' || v_refund.currency,
       'REFUND', 'ALIGNED', v_provider_ref, 'PROVIDER_WEBHOOK', v_caller, p_correlation_id);
    END IF;

    -- Recovery portion is funded by a receivable, not by escrow value.
    IF v_recovery > 0 THEN
      INSERT INTO financial_schema.financial_ledger_entries (
        transaction_reference, entry_sequence, debit_credit_type, amount, currency,
        source, destination, entry_type, reconciliation_status,
        external_ledger_reference, external_evidence_type, created_by, correlation_id
      ) VALUES
      ('TXN-REFUND-RECOVERY-' || v_refund.id::text, 1, 'DEBIT', v_recovery, v_refund.currency,
       'REFUND_RECEIVABLE_TRANSPORTER_' || v_refund.currency,
       'EXTERNAL_REFUND_CLEARING_' || v_refund.currency,
       'REFUND', 'ALIGNED', v_provider_ref, 'PROVIDER_WEBHOOK', v_caller, p_correlation_id),
      ('TXN-REFUND-RECOVERY-' || v_refund.id::text, 2, 'CREDIT', v_recovery, v_refund.currency,
       'REFUND_RECEIVABLE_TRANSPORTER_' || v_refund.currency,
       'EXTERNAL_REFUND_CLEARING_' || v_refund.currency,
       'REFUND', 'ALIGNED', v_provider_ref, 'PROVIDER_WEBHOOK', v_caller, p_correlation_id);
    END IF;

    -- Commission reversal is contra-revenue funding part of the refund outflow.
    IF v_commission > 0 THEN
      INSERT INTO financial_schema.financial_ledger_entries (
        transaction_reference, entry_sequence, debit_credit_type, amount, currency,
        source, destination, entry_type, reconciliation_status,
        external_ledger_reference, external_evidence_type, created_by, correlation_id
      ) VALUES
      ('TXN-REFUND-FEE-' || v_refund.id::text, 1, 'DEBIT', v_commission, v_refund.currency,
       'PLATFORM_COMMISSION_REVERSAL_' || v_refund.currency,
       'EXTERNAL_REFUND_CLEARING_' || v_refund.currency,
       'FEE', 'ALIGNED', v_provider_ref, 'PROVIDER_WEBHOOK', v_caller, p_correlation_id),
      ('TXN-REFUND-FEE-' || v_refund.id::text, 2, 'CREDIT', v_commission, v_refund.currency,
       'PLATFORM_COMMISSION_REVERSAL_' || v_refund.currency,
       'EXTERNAL_REFUND_CLEARING_' || v_refund.currency,
       'FEE', 'ALIGNED', v_provider_ref, 'PROVIDER_WEBHOOK', v_caller, p_correlation_id);
    END IF;

    -- Recovery obligation: recognised, never assumed recovered.
    IF v_recovery > 0 THEN
      INSERT INTO financial_schema.recovery_obligations (
        obligation_reference, escrow_id, contract_id, settlement_request_id, refund_id,
        responsible_party_id, amount, recovered_amount, currency, status, reason, source,
        created_by, correlation_id, version, is_deleted
      )
      SELECT
        'RCV-OBL-' || v_refund.id::text,
        e.id, e.contract_id, v_settlement_id, v_refund.id,
        b.transporter_id, v_recovery, 0, v_refund.currency, 'OUTSTANDING',
        'Post-settlement refund recovery: ' || v_refund.refund_reference,
        'POST_SETTLEMENT_REFUND', v_caller, p_correlation_id, 1, FALSE
      FROM financial_schema.escrow_records e
      LEFT JOIN logistics_schema.contracts c ON c.id = e.contract_id
      LEFT JOIN logistics_schema.bookings b ON b.id = c.booking_id
      WHERE e.id = v_refund.escrow_id
      ON CONFLICT (obligation_reference) DO NOTHING;
    END IF;

    UPDATE financial_schema.refund_outbound_instructions
    SET status = 'CONFIRMED',
        provider_execution_reference = COALESCE(v_instruction.provider_execution_reference, v_provider_ref),
        updated_at = now(),
        version = version + 1
    WHERE id = p_instruction_id AND is_deleted = FALSE;

    UPDATE financial_schema.refund_instructions
    SET status = 'CONFIRMED',
        external_confirmation_status = 'CONFIRMED',
        external_execution_reference = COALESCE(v_instruction.provider_execution_reference, v_provider_ref),
        confirmed_at = now(),
        accounting_status = 'RECOGNIZED',
        accounting_recognized_at = now(),
        ledger_transaction_reference = CASE WHEN v_funded > 0 THEN v_ledger_ref ELSE NULL END,
        funded_refund_amount = v_funded,
        commission_reversal_amount = v_commission,
        recovery_refund_amount = v_recovery,
        settlement_request_id = v_settlement_id,
        updated_at = now(),
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = COALESCE(version, 1) + 1
    WHERE id = v_instruction.refund_id AND is_deleted = FALSE;

    -- D7: a payment intent that is fully refunded becomes REFUNDED.
    SELECT COALESCE(SUM(amount), 0) INTO v_intent_refunded
    FROM financial_schema.refund_instructions
    WHERE payment_intent_id = v_refund.payment_intent_id
      AND status = 'CONFIRMED'
      AND is_deleted = FALSE;

    SELECT amount INTO v_intent_total
    FROM financial_schema.payment_intents
    WHERE id = v_refund.payment_intent_id AND is_deleted = FALSE;

    IF v_intent_refunded >= v_intent_total - 0.005 THEN
      UPDATE financial_schema.payment_intents
      SET status = 'REFUNDED',
          updated_at = now(),
          updated_by = v_caller,
          version = COALESCE(version, 1) + 1
      WHERE id = v_refund.payment_intent_id AND is_deleted = FALSE;
    END IF;

    -- D7: close the escrow only when the whole funded amount was refunded and no
    -- settlement activity remains. A settled escrow stays RELEASED/PARTIAL_RELEASE.
    v_position := public.escrow_financial_position(v_refund.escrow_id, NULL);
    v_refundable_after := (v_position->>'refundable_balance')::NUMERIC(12,2);
    v_held_after := (v_position->>'held_balance')::NUMERIC(12,2);
    v_settled_after := (v_position->>'confirmed_settlements')::NUMERIC(12,2);
    v_reserved_settlements_after := (v_position->>'reserved_settlements')::NUMERIC(12,2);

    SELECT state INTO v_state
    FROM financial_schema.escrow_records
    WHERE id = v_refund.escrow_id AND is_deleted = FALSE;

    IF v_refundable_after <= 0.005
       AND v_held_after <= 0.005
       AND v_settled_after = 0
       AND v_reserved_settlements_after = 0
       AND v_state NOT IN ('RELEASED', 'PARTIAL_RELEASE', 'DISPUTE_HOLD', 'ESCROW_CLOSED') THEN
      UPDATE financial_schema.escrow_records
      SET state = 'ESCROW_CLOSED',
          updated_at = now(),
          updated_by = v_caller,
          correlation_id = COALESCE(p_correlation_id, correlation_id),
          version = COALESCE(version, 1) + 1
      WHERE id = v_refund.escrow_id AND is_deleted = FALSE;
    END IF;

    IF (SELECT status FROM financial_schema.refund_instructions WHERE id = v_instruction.refund_id) <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: refund % is not CONFIRMED', v_instruction.refund_id;
    END IF;
    IF (SELECT accounting_status FROM financial_schema.refund_instructions WHERE id = v_instruction.refund_id) <> 'RECOGNIZED' THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: refund % is not accounting RECOGNIZED', v_instruction.refund_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'refund_confirmed_and_recognized',
        'instruction_id', p_instruction_id::text,
        'refund_id', v_instruction.refund_id::text,
        'refund_status', 'CONFIRMED',
        'instruction_status', 'CONFIRMED',
        'provider_reference', v_provider_ref,
        'amount', v_refund.amount,
        'currency', v_refund.currency,
        'recipient_id', v_refund.recipient_id::text,
        'funded_refund_amount', v_funded,
        'commission_reversal_amount', v_commission,
        'recovery_refund_amount', v_recovery,
        'settlement_request_id', v_settlement_id::text,
        'ledger_transaction_reference', CASE WHEN v_funded > 0 THEN v_ledger_ref ELSE NULL END,
        'funds_moved', TRUE,
        'external_execution', 'PROVIDER_CONFIRMED',
        'accounting_status', 'RECOGNIZED',
        'accounting_recognized', TRUE,
        'recovery_obligation_recognized', v_recovery > 0,
        'funds_recovered', FALSE,
        'message', 'Refund externally confirmed and accounting recognised atomically. Any recovery obligation is recorded but not treated as recovered.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) TO service_role;

COMMENT ON FUNCTION public.confirm_refund_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) IS
  'I-7 WS2: the only refund confirmation path. Validates provider evidence, writes the funded/recovery/commission ledger pairs atomically, applies D7 status effects, and records (but does not recover) any post-settlement obligation. Service-role only.';

-- ============================================================
-- SECTION 2: record_recovery_receipt - evidenced recovery only
-- ============================================================
CREATE OR REPLACE FUNCTION public.record_recovery_receipt(
    p_obligation_id UUID,
    p_amount NUMERIC,
    p_external_reference VARCHAR,
    p_evidence_type VARCHAR,
    p_received_at TIMESTAMPTZ DEFAULT NULL::timestamptz,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_caller UUID;
    v_obligation financial_schema.recovery_obligations%ROWTYPE;
    v_receipt_id UUID;
    v_receipt_ref TEXT;
    v_ledger_ref TEXT;
    v_new_recovered NUMERIC(12,2);
    v_new_status VARCHAR(30);
BEGIN
    v_caller := auth.uid();
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: recovery receipts require the trusted service_role context';
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'INVALID_RECOVERY_AMOUNT: recovery amount must be positive';
    END IF;
    IF p_external_reference IS NULL OR btrim(p_external_reference) = '' OR length(p_external_reference) > 255 THEN
        RAISE EXCEPTION 'INVALID_EXTERNAL_REFERENCE: an external reference of 1..255 characters is required';
    END IF;
    IF UPPER(COALESCE(p_evidence_type, '')) NOT IN ('BANK_STATEMENT', 'PROVIDER_STATEMENT', 'MANUAL_REVIEW') THEN
        RAISE EXCEPTION 'INVALID_EVIDENCE_TYPE: % is not a supported recovery evidence type', p_evidence_type;
    END IF;

    SELECT * INTO v_obligation
    FROM financial_schema.recovery_obligations
    WHERE id = p_obligation_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_obligation.id IS NULL THEN
        RAISE EXCEPTION 'RECOVERY_OBLIGATION_NOT_FOUND: obligation % not found', p_obligation_id;
    END IF;
    IF v_obligation.status IN ('RECOVERED', 'CANCELLED') THEN
        RAISE EXCEPTION 'RECOVERY_OBLIGATION_CLOSED: obligation % is %', p_obligation_id, v_obligation.status;
    END IF;

    v_new_recovered := v_obligation.recovered_amount + p_amount;
    IF v_new_recovered > v_obligation.amount + 0.005 THEN
        RAISE EXCEPTION 'RECOVERY_EXCEEDS_OBLIGATION: recovered % exceeds obligation amount %',
            v_new_recovered, v_obligation.amount;
    END IF;
    IF v_new_recovered >= v_obligation.amount - 0.005 THEN
        v_new_recovered := v_obligation.amount;
        v_new_status := 'RECOVERED';
    ELSE
        v_new_status := 'PARTIALLY_RECOVERED';
    END IF;

    v_receipt_id := gen_random_uuid();
    v_receipt_ref := 'RCV-RCPT-' || v_receipt_id::text;
    v_ledger_ref := 'TXN-RCV-' || v_receipt_id::text;

    INSERT INTO financial_schema.recovery_receipts (
        id, receipt_reference, obligation_id, amount, currency,
        external_reference, evidence_type, received_at,
        ledger_transaction_reference, recorded_by, correlation_id
    ) VALUES (
        v_receipt_id, v_receipt_ref, p_obligation_id, p_amount, v_obligation.currency,
        btrim(p_external_reference), UPPER(p_evidence_type), COALESCE(p_received_at, now()),
        v_ledger_ref, v_caller, p_correlation_id
    );

    INSERT INTO financial_schema.financial_ledger_entries (
        transaction_reference, entry_sequence, debit_credit_type, amount, currency,
        source, destination, entry_type, reconciliation_status,
        external_ledger_reference, external_evidence_type, created_by, correlation_id
    ) VALUES
    (v_ledger_ref, 1, 'DEBIT', p_amount, v_obligation.currency,
     'EXTERNAL_RECOVERY_CLEARING_' || v_obligation.currency,
     'REFUND_RECEIVABLE_TRANSPORTER_' || v_obligation.currency,
     'RECOVERY', 'ALIGNED', btrim(p_external_reference), UPPER(p_evidence_type), v_caller, p_correlation_id),
    (v_ledger_ref, 2, 'CREDIT', p_amount, v_obligation.currency,
     'EXTERNAL_RECOVERY_CLEARING_' || v_obligation.currency,
     'REFUND_RECEIVABLE_TRANSPORTER_' || v_obligation.currency,
     'RECOVERY', 'ALIGNED', btrim(p_external_reference), UPPER(p_evidence_type), v_caller, p_correlation_id);

    UPDATE financial_schema.recovery_obligations
    SET recovered_amount = v_new_recovered,
        status = v_new_status,
        updated_at = now(),
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = COALESCE(version, 1) + 1
    WHERE id = p_obligation_id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'recovery_receipt_recorded',
        'obligation_id', p_obligation_id::text,
        'receipt_id', v_receipt_id::text,
        'receipt_reference', v_receipt_ref,
        'amount', p_amount,
        'recovered_amount', v_new_recovered,
        'outstanding_amount', v_obligation.amount - v_new_recovered,
        'obligation_status', v_new_status,
        'currency', v_obligation.currency,
        'ledger_transaction_reference', v_ledger_ref,
        'funds_recovered', true,
        'external_execution', 'EXTERNALLY_EVIDENCED',
        'message', 'Recovery receipt recorded against the obligation from confirmed external evidence.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.record_recovery_receipt(UUID, NUMERIC, VARCHAR, VARCHAR, TIMESTAMPTZ, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_recovery_receipt(UUID, NUMERIC, VARCHAR, VARCHAR, TIMESTAMPTZ, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.record_recovery_receipt(UUID, NUMERIC, VARCHAR, VARCHAR, TIMESTAMPTZ, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.record_recovery_receipt(UUID, NUMERIC, VARCHAR, VARCHAR, TIMESTAMPTZ, UUID) TO service_role;

COMMENT ON FUNCTION public.record_recovery_receipt(UUID, NUMERIC, VARCHAR, VARCHAR, TIMESTAMPTZ, UUID) IS
  'I-7 WS2: records an externally evidenced recovery receipt. Service-role only. Never automatic; never deducts from future payouts.';

-- ============================================================
-- SECTION 3: Post-conditions
-- ============================================================
DO $ws2_refund_post$
DECLARE
  v_def TEXT;
BEGIN
  SELECT pg_get_functiondef(p.oid) INTO v_def
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'confirm_refund_via_webhook';
  IF v_def IS NULL OR v_def NOT LIKE '%TXN-REFUND-RECOVERY-%' THEN
    RAISE EXCEPTION '098 POST: confirm_refund_via_webhook is not the WS2 accounting implementation';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.confirm_refund_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '098 POST: confirm_refund_via_webhook grants are not service_role-only';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.record_recovery_receipt(uuid,numeric,varchar,varchar,timestamptz,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.record_recovery_receipt(uuid,numeric,varchar,varchar,timestamptz,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '098 POST: record_recovery_receipt grants are not service_role-only';
  END IF;
END
$ws2_refund_post$;

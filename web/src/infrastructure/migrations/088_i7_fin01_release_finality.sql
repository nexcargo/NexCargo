-- ============================================================================
-- NexCargo Migration 088 - I-7-FIN-01 Financial Release Finality
--
-- Problem corrected (evidence gathered against the live development schema,
-- migrations 076/078/080/082/085/086/087 and the complete application call graph):
--
--   1. public.execute_settlement() treated an INTERNAL authorisation as
--      completed financial execution. On approval it wrote four ledger rows with
--      reconciliation_status='ALIGNED' and advanced the escrow to RELEASED or
--      PARTIAL_RELEASE, although no bank/provider had confirmed any movement.
--      RELEASED therefore meant "NexCargo authorised it", not "funds moved".
--
--   2. public.resolve_dispute_financial_outcome() similarly set the escrow to
--      RELEASED/PARTIAL_RELEASE while returning funds_moved=false. The state and
--      the payload contradicted each other.
--
--   3. No settlement-confirmation RPC existed. The settlement webhook could only
--      acknowledge an already-EXECUTED settlement (or 409), so external evidence
--      had no authoritative write path.
--
-- Governing authority:
--   PROMPT 0 v1.3: the bank or authorised payment provider is the sole external
--     financial execution authority; NexCargo sends instructions.
--   MOD-005 §4.3/§7.4: settlement approval is internal and is not execution; no
--     release occurs without bank confirmation.
--   MOD-013 §5.5 / ESS-001D §13: financial state changes require external
--     confirmation evidence; ledger immutability and double-entry integrity.
--
-- Semantic model implemented with EXISTING structures (no new states/tables/
-- columns):
--   * Authorisation        = settlement_requests.approval_status='APPROVED'
--                            (SUPER_ADMIN approval, unchanged).
--   * Settlement instruction = execute_settlement() now records a deterministic
--                            instruction reference in bank_execution_reference,
--                            writes a PENDING (not ALIGNED) double-entry pair and
--                            moves FUNDS_LOCKED -> RELEASE_ELIGIBLE only.
--   * External confirmation = NEW public.confirm_settlement_via_webhook(), which
--                            binds the provider reference to the instruction,
--                            validates amount/currency/recipient, and is
--                            service_role-only (trusted HMAC webhook ingress).
--   * Financial completion  = approval_status='EXECUTED' + escrow RELEASED/
--                            PARTIAL_RELEASE + ledger reconciliation_status
--                            'ALIGNED' + escrow external_transaction_ref /
--                            bank_confirmation_status='CONFIRMED', all written
--                            atomically by the confirmation RPC.
--
-- Not changed by this migration: confirm_payment_via_webhook (funding),
-- approve_settlement, initiate_payment_intent, accept_and_finalize_contract,
-- complete_contract, get_escrow_with_details, update_platform_fee_config,
-- raise_dispute_hold, and the I-6 contract-completion gate.
--
-- ROLLBACK (forward-only file; run only with LA authorization):
--   Restore the 078/080/086/087 definitions from those files and
--   DROP FUNCTION IF EXISTS public.confirm_settlement_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid);
--   DELETE FROM supabase_migrations.schema_migrations WHERE name = '088_i7_fin01_release_finality';
-- ============================================================================

-- ============================================================
-- SECTION 0: Preconditions
-- ============================================================
DO $fin01_pre$
BEGIN
  IF to_regprocedure('public.execute_settlement(uuid,uuid)') IS NULL
     OR to_regprocedure('public.create_settlement_request(uuid,character varying,character varying,numeric,uuid)') IS NULL
     OR to_regprocedure('public.advance_escrow_state(uuid,character varying,uuid)') IS NULL
     OR to_regprocedure('public.resolve_dispute_financial_outcome(uuid,character varying,text,uuid)') IS NULL THEN
    RAISE EXCEPTION '088 PRE: a required settlement/escrow function is absent';
  END IF;
  IF to_regprocedure('public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)') IS NULL THEN
    RAISE EXCEPTION '088 PRE: I-7.1 confirm_payment_via_webhook is absent';
  END IF;
  IF to_regclass('financial_schema.settlement_requests') IS NULL
     OR to_regclass('financial_schema.escrow_records') IS NULL
     OR to_regclass('financial_schema.financial_ledger_entries') IS NULL
     OR to_regclass('financial_schema.provider_webhook_events') IS NULL THEN
    RAISE EXCEPTION '088 PRE: a required financial table is absent';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_schema='financial_schema' AND table_name='settlement_requests'
                   AND column_name='bank_execution_reference')
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_schema='financial_schema' AND table_name='escrow_records'
                   AND column_name='external_transaction_ref')
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_schema='financial_schema' AND table_name='escrow_records'
                   AND column_name='bank_confirmation_status') THEN
    RAISE EXCEPTION '088 PRE: a required confirmation column is absent';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
                 WHERE n.nspname='public' AND p.proname='advance_escrow_state'
                   AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']) THEN
    RAISE EXCEPTION '088 PRE: migration 087 hardening is not present';
  END IF;
END
$fin01_pre$;

-- ============================================================
-- SECTION 1: execute_settlement -> settlement INSTRUCTION, not execution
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
    v_released DECIMAL(12,2);
    v_remaining DECIMAL(12,2);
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

    -- Lock the settlement request. Instruction issuance is idempotent on the
    -- deterministic instruction reference.
    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE id = p_settlement_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_settlement.id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_FOUND: settlement request % not found', p_settlement_id;
    END IF;

    -- Already externally confirmed: report completion, never re-instruct.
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

    -- Instruction already issued and awaiting provider confirmation.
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

    -- Only an APPROVED settlement may be instructed. PENDING needs explicit
    -- approval; FAILED needs re-approval through the normal authority path.
    IF v_settlement.approval_status <> 'APPROVED' THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_APPROVED: settlement request % is in status %, must be APPROVED before instruction',
            p_settlement_id, v_settlement.approval_status;
    END IF;

    -- Lock escrow.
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

    -- I-6 contract-completion gate (unchanged).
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

    -- Financial authority: paying party or governance; MODERATOR excluded.
    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');
    IF NOT COALESCE(
           v_caller = v_shipper_id
        OR v_role IN ('ADMIN', 'SUPER_ADMIN'),
        FALSE) THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorized to instruct settlement %', p_settlement_id;
    END IF;

    -- Escrow must be releasable. DISPUTE_HOLD is allowed only after a recorded
    -- dispute decision; the decision RPC keeps the escrow on hold, so the
    -- instruction must not silently release it.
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

    -- Authoritative amount = outstanding balance, never the original escrow
    -- amount on a partially released escrow. This keeps PARTIAL_RELEASE
    -- remaining balances accurate and prevents double release.
    SELECT COALESCE(SUM(settlement_amount), 0) INTO v_released
    FROM financial_schema.settlement_requests
    WHERE escrow_id = v_escrow.id
      AND approval_status = 'EXECUTED'
      AND is_deleted = FALSE;

    v_remaining := v_escrow.amount - v_released;

    IF v_remaining IS NULL OR v_remaining <= 0 THEN
        RAISE EXCEPTION 'ESCROW_FULLY_RELEASED: escrow % has no remaining balance (amount %, released %)',
            v_escrow.id, v_escrow.amount, v_released;
    END IF;

    IF v_settlement.settlement_type = 'FULL' THEN
        v_authoritative_amount := v_remaining;
    ELSE
        IF v_settlement.settlement_amount > v_remaining THEN
            RAISE EXCEPTION 'SETTLEMENT_EXCEEDS_ESCROW: requested % exceeds remaining escrow balance %',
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

    -- Ledger entries are INSTRUCTIONS (PENDING), not completed movements.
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

    -- Escrow: an instruction may make the escrow release-eligible, but it may
    -- never move it to RELEASED/PARTIAL_RELEASE. Disputed escrows stay on hold.
    IF v_escrow.state = 'FUNDS_LOCKED' THEN
        PERFORM public.advance_escrow_state(v_escrow.id, 'RELEASE_ELIGIBLE', p_correlation_id);
        v_escrow_state_after := 'RELEASE_ELIGIBLE';
    ELSE
        v_escrow_state_after := v_escrow.state;
    END IF;

    -- Record the instruction reference. approval_status remains APPROVED: the
    -- settlement is authorised and instructed, not executed.
    v_new_version := COALESCE(v_settlement.version, 1) + 1;
    UPDATE financial_schema.settlement_requests
    SET bank_execution_reference = v_instruction_ref,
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

COMMENT ON FUNCTION public.execute_settlement(UUID, UUID) IS
  'I-7-FIN-01: issues a settlement instruction (PENDING ledger pair + bank_execution_reference) and leaves the escrow release-eligible. It does NOT execute funds. Only confirm_settlement_via_webhook() may mark the settlement EXECUTED and the escrow RELEASED/PARTIAL_RELEASE.';

-- ============================================================
-- SECTION 2: confirm_settlement_via_webhook -> authoritative completion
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
BEGIN
    -- External confirmation is reserved for the trusted server-side webhook
    -- ingress. A client or participant can never mark a settlement EXECUTED.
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

    IF v_provider_ref = '' OR length(v_provider_ref) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_REFERENCE: a provider reference of 1..255 characters is required';
    END IF;

    -- A failure callback for an already-confirmed settlement is an out-of-order
    -- provider event. Do not regress confirmed financial completion.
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

    -- A confirmation must bind to a previously issued instruction.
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

    -- Failure callback: records the failure without any financial completion.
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

    -- Lock and validate escrow / contract / booking.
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

    -- Authoritative amount comes from the PENDING instruction ledger, not from
    -- the provider and not from a fresh fee calculation. This binds the
    -- confirmation to the exact instructed movement.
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
        WHEN v_settlement.settlement_type IN ('MILESTONE', 'REFUND') THEN 'PARTIAL_RELEASE'
        ELSE 'RELEASED'
    END;

    -- Promote the instruction entries to confirmed movements.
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

    -- Post-state assertions.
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

COMMENT ON FUNCTION public.confirm_settlement_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) IS
  'I-7-FIN-01: the only path that may complete a settlement. Binds a provider reference to an issued instruction, validates amount/currency/recipient against authoritative records, promotes PENDING ledger entries to ALIGNED, sets approval_status=EXECUTED and moves the escrow to RELEASED/PARTIAL_RELEASE atomically. Service-role webhook ingress only.';

-- ============================================================
-- SECTION 3: Dispute decision records authority, never asserts release
-- ============================================================
CREATE OR REPLACE FUNCTION public.resolve_dispute_financial_outcome(
    p_escrow_id UUID,
    p_outcome VARCHAR(30),
    p_resolution_summary TEXT DEFAULT NULL::text,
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

    -- The decision is recorded, but the escrow remains on hold. Release only
    -- happens when the authorised payment provider confirms execution.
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
        'release_authorised', true,
        'settlement_instruction_required', true,
        'funds_moved', false,
        'external_execution', 'AUTHORISED_PAYMENT_PROVIDER_ONLY',
        'message', 'Financial dispute decision recorded. The escrow remains on hold until a settlement instruction is externally confirmed.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) TO authenticated;

COMMENT ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) IS
  'I-7-FIN-01: records an ADMIN/SUPER_ADMIN financial dispute decision. It does not release funds or move the escrow out of DISPUTE_HOLD; a settlement instruction followed by authoritative provider confirmation is required.';

-- ============================================================
-- SECTION 4: create_settlement_request — dispute-aware, forward-only
-- ============================================================
CREATE OR REPLACE FUNCTION public.create_settlement_request(
    p_escrow_id UUID,
    p_trigger_event VARCHAR(30),
    p_settlement_type VARCHAR(20),
    p_settlement_amount NUMERIC(12,2),
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','public' AS $function$
DECLARE
    v_caller UUID;
    v_role TEXT;
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_settlement financial_schema.settlement_requests%ROWTYPE;
    v_new_version INTEGER;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found', p_escrow_id;
    END IF;

    IF v_escrow.contract_id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_COMPLETED: escrow % has no associated contract', p_escrow_id;
    END IF;

    SELECT * INTO v_contract
    FROM logistics_schema.contracts
    WHERE id = v_escrow.contract_id AND is_deleted = FALSE;

    IF v_contract.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: contract % referenced by escrow % not found', v_escrow.contract_id, p_escrow_id;
    END IF;

    IF v_contract.acceptance_status <> 'COMPLETED' THEN
        RAISE EXCEPTION 'CONTRACT_NOT_COMPLETED: settlement requires contracts.acceptance_status = COMPLETED, got %', v_contract.acceptance_status;
    END IF;

    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references booking % that does not exist', v_contract.id, v_contract.booking_id;
    END IF;

    IF v_escrow.state NOT IN ('FUNDS_LOCKED', 'RELEASE_ELIGIBLE', 'PARTIAL_RELEASE', 'DISPUTE_HOLD') THEN
        RAISE EXCEPTION 'ESCROW_NOT_READY_FOR_CREATION: escrow % is in state %, cannot create settlement request', p_escrow_id, v_escrow.state;
    END IF;

    -- A disputed escrow may only become a settlement after a financial decision
    -- by ADMIN/SUPER_ADMIN. The decision itself still does not release funds.
    IF v_escrow.state = 'DISPUTE_HOLD' THEN
        v_role := COALESCE(public.effective_user_role(), '');
        IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
            RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may create a settlement from DISPUTE_HOLD';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM logistics_schema.dispute_cases
            WHERE related_escrow_id = p_escrow_id
              AND is_deleted = FALSE
              AND status = 'RESOLVED'
              AND resolution_outcome IS NOT NULL
              AND decision_timestamp IS NOT NULL
        ) THEN
            RAISE EXCEPTION 'DISPUTE_NOT_DECIDED: escrow % has no recorded financial dispute decision', p_escrow_id;
        END IF;
    END IF;

    -- Only live, not-yet-executed requests block a new request. A confirmed
    -- EXECUTED milestone must not prevent the next milestone.
    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE escrow_id = p_escrow_id
      AND approval_status IN ('PENDING', 'APPROVED')
      AND is_deleted = FALSE;

    IF v_settlement.id IS NOT NULL THEN
        RAISE EXCEPTION 'ACTIVE_SETTLEMENT_EXISTS: escrow % already has an active settlement request (status %)', p_escrow_id, v_settlement.approval_status;
    END IF;

    v_new_version := COALESCE((SELECT MAX(version) FROM financial_schema.settlement_requests WHERE escrow_id = p_escrow_id), 0) + 1;

    INSERT INTO financial_schema.settlement_requests (
        escrow_id, trigger_event, requested_by_module, approval_status,
        settlement_type, settlement_amount, created_by, correlation_id, version, is_deleted
    ) VALUES (
        p_escrow_id, p_trigger_event, 'MOD-003', 'PENDING',
        p_settlement_type, p_settlement_amount, v_caller, p_correlation_id, v_new_version, FALSE
    )
    RETURNING * INTO v_settlement;

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'settlement_request_created',
        'settlement_id', v_settlement.id::text,
        'escrow_id', v_settlement.escrow_id::text,
        'approval_status', v_settlement.approval_status,
        'settlement_type', v_settlement.settlement_type,
        'settlement_amount', v_settlement.settlement_amount,
        'message', 'Settlement request created and pending approval'
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) TO authenticated;

COMMENT ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) IS
  'I-7-FIN-01: creates a settlement request (authorisation stage only). Allows DISPUTE_HOLD only after an ADMIN/SUPER_ADMIN decision and restricts it to governance. Requires contract COMPLETED; does not execute or release funds.';

-- ============================================================
-- SECTION 5: advance_escrow_state — no release/closure without confirmation
-- ============================================================
CREATE OR REPLACE FUNCTION public.advance_escrow_state(
    p_escrow_id UUID,
    p_target_state VARCHAR,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_row financial_schema.escrow_records%ROWTYPE;
    v_caller UUID;
    v_role TEXT;
    v_new_version INTEGER;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_is_privileged BOOLEAN := FALSE;
    v_is_participant BOOLEAN := FALSE;
    v_is_creator BOOLEAN := FALSE;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    SELECT * INTO v_row
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_row.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found or deleted', p_escrow_id;
    END IF;

    IF p_target_state NOT IN (
        'PENDING_CREATION', 'FUNDS_INITIATED', 'FUNDS_CONFIRMED',
        'FUNDS_LOCKED', 'RELEASE_ELIGIBLE', 'RELEASED',
        'PARTIAL_RELEASE', 'DISPUTE_HOLD', 'ESCROW_CLOSED'
    ) THEN
        RAISE EXCEPTION 'INVALID_TARGET_STATE: % is not a valid escrow state', p_target_state;
    END IF;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');

    IF v_role IN ('MODERATOR', 'DISPATCHER') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: role % may not advance a financial escrow state', v_role;
    END IF;

    v_is_privileged := COALESCE(v_role IN ('ADMIN', 'SUPER_ADMIN'), FALSE);
    v_is_creator := COALESCE(v_row.created_by = v_caller, FALSE);

    IF v_row.contract_id IS NOT NULL THEN
        SELECT * INTO v_contract
        FROM logistics_schema.contracts
        WHERE id = v_row.contract_id AND is_deleted = FALSE;

        IF v_contract.id IS NOT NULL AND v_contract.booking_id IS NOT NULL THEN
            SELECT * INTO v_booking
            FROM logistics_schema.bookings
            WHERE id = v_contract.booking_id AND is_deleted = FALSE;

            IF v_booking.id IS NOT NULL THEN
                v_is_participant := COALESCE(
                    v_caller = v_booking.shipper_id OR v_caller = v_booking.transporter_id,
                    FALSE
                );
            END IF;
        END IF;
    END IF;

    IF NOT v_is_privileged AND NOT v_is_participant AND NOT v_is_creator THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not a participant or privileged actor for escrow %', p_escrow_id;
    END IF;

    IF NOT v_is_privileged THEN
        IF v_row.state = 'DISPUTE_HOLD' THEN
            RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may move an escrow out of DISPUTE_HOLD';
        END IF;
        IF p_target_state IN ('FUNDS_CONFIRMED', 'FUNDS_LOCKED') THEN
            RAISE EXCEPTION 'ACCESS_DENIED: payment confirmation is reserved to the trusted provider webhook';
        END IF;
        IF p_target_state = 'ESCROW_CLOSED' THEN
            RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may close an escrow';
        END IF;
    END IF;

    IF v_row.state = p_target_state THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'escrow_state_already',
            'escrow_id', v_row.id::text,
            'state', p_target_state,
            'message', 'Escrow already in target state. Returned idempotently.'
        );
    END IF;

    -- I-7-FIN-01: a financial release is a confirmed external event. No caller
    -- may move an escrow to RELEASED/PARTIAL_RELEASE without an EXECUTED
    -- settlement that was completed by the provider confirmation RPC.
    IF p_target_state IN ('RELEASED', 'PARTIAL_RELEASE') THEN
        IF NOT EXISTS (
            SELECT 1 FROM financial_schema.settlement_requests
            WHERE escrow_id = v_row.id
              AND approval_status = 'EXECUTED'
              AND is_deleted = FALSE
        ) THEN
            RAISE EXCEPTION 'RELEASE_NOT_CONFIRMED: escrow % has no externally confirmed settlement', p_escrow_id;
        END IF;
    END IF;

    -- I-7-FIN-01: closure must not conceal an unresolved obligation.
    IF p_target_state = 'ESCROW_CLOSED' THEN
        IF EXISTS (
            SELECT 1 FROM financial_schema.settlement_requests
            WHERE escrow_id = v_row.id
              AND is_deleted = FALSE
              AND approval_status IN ('PENDING', 'APPROVED')
        ) THEN
            RAISE EXCEPTION 'UNRESOLVED_SETTLEMENT_OBLIGATION: escrow % has a pending or instructed settlement', p_escrow_id;
        END IF;
        IF EXISTS (
            SELECT 1 FROM financial_schema.financial_ledger_entries l
            WHERE l.is_deleted = FALSE
              AND l.reconciliation_status = 'PENDING'
              AND l.transaction_reference IN (
                  SELECT 'TXN-STL-INSTR-' || s.id::text
                  FROM financial_schema.settlement_requests s
                  WHERE s.escrow_id = v_row.id
              )
        ) THEN
            RAISE EXCEPTION 'UNRESOLVED_LEDGER_OBLIGATION: escrow % has PENDING settlement ledger entries', p_escrow_id;
        END IF;
    END IF;

    CASE v_row.state
        WHEN 'PENDING_CREATION' THEN
            IF p_target_state NOT IN ('FUNDS_INITIATED') THEN
                RAISE EXCEPTION 'INVALID_TRANSITION: cannot go from % to %', v_row.state, p_target_state;
            END IF;
        WHEN 'FUNDS_INITIATED' THEN
            IF p_target_state NOT IN ('FUNDS_CONFIRMED') THEN
                RAISE EXCEPTION 'INVALID_TRANSITION: cannot go from % to %', v_row.state, p_target_state;
            END IF;
        WHEN 'FUNDS_CONFIRMED' THEN
            IF p_target_state NOT IN ('FUNDS_LOCKED') THEN
                RAISE EXCEPTION 'INVALID_TRANSITION: cannot go from % to %', v_row.state, p_target_state;
            END IF;
        WHEN 'FUNDS_LOCKED' THEN
            IF p_target_state NOT IN ('RELEASE_ELIGIBLE', 'DISPUTE_HOLD') THEN
                RAISE EXCEPTION 'INVALID_TRANSITION: cannot go from % to %', v_row.state, p_target_state;
            END IF;
        WHEN 'RELEASE_ELIGIBLE' THEN
            IF p_target_state NOT IN ('RELEASED', 'PARTIAL_RELEASE') THEN
                RAISE EXCEPTION 'INVALID_TRANSITION: cannot go from % to %', v_row.state, p_target_state;
            END IF;
        WHEN 'PARTIAL_RELEASE' THEN
            IF p_target_state NOT IN ('RELEASED', 'ESCROW_CLOSED', 'DISPUTE_HOLD') THEN
                RAISE EXCEPTION 'INVALID_TRANSITION: cannot go from % to %', v_row.state, p_target_state;
            END IF;
        WHEN 'DISPUTE_HOLD' THEN
            IF p_target_state NOT IN ('RELEASED', 'PARTIAL_RELEASE', 'ESCROW_CLOSED') THEN
                RAISE EXCEPTION 'INVALID_TRANSITION: cannot go from % to %', v_row.state, p_target_state;
            END IF;
        WHEN 'RELEASED', 'ESCROW_CLOSED' THEN
            RAISE EXCEPTION 'FINAL_STATE_REACHED: escrow is in terminal state %, cannot transition to %', v_row.state, p_target_state;
        ELSE
            RAISE EXCEPTION 'UNKNOWN_STATE: escrow is in unexpected state %', v_row.state;
    END CASE;

    v_new_version := COALESCE(v_row.version, 1) + 1;

    UPDATE financial_schema.escrow_records
    SET state = p_target_state,
        updated_at = now(),
        version = v_new_version,
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id)
    WHERE id = p_escrow_id
      AND version IS NOT DISTINCT FROM v_row.version
      AND is_deleted = FALSE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'VERSION_CONFLICT: escrow version mismatch, retry required';
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'escrow_state_advanced',
        'escrow_id', v_row.id::text,
        'state_from', v_row.state,
        'state_to', p_target_state,
        'new_version', v_new_version,
        'updated_at', now()::text
    );
END;
$function$;

COMMENT ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) IS
  'Internal escrow transition primitive (I-7.3.2 + I-7-FIN-01). Executable only by its postgres owner. Denies MODERATOR/DISPATCHER, restricts participants, reserves payment confirmation/closure to governance or provider ingress, refuses RELEASED/PARTIAL_RELEASE without an EXECUTED settlement, and refuses ESCROW_CLOSED while a settlement or PENDING ledger obligation remains.';

REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM authenticated;
REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM service_role;

-- ============================================================
-- SECTION 6: Postconditions
-- ============================================================
DO $fin01_post$
DECLARE
    v_def TEXT;
    v_hash TEXT;
    v_expected RECORD;
BEGIN
    -- 6.1 execute_settlement is an instruction, not execution.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'execute_settlement';
    IF v_def IS NULL THEN
        RAISE EXCEPTION '088 POST: execute_settlement is absent';
    END IF;
    IF position('settlement_instruction_issued' IN v_def) = 0
       OR position('TXN-STL-INSTR-' IN v_def) = 0
       OR position('AWAITING_AUTHORISED_PROVIDER_CONFIRMATION' IN v_def) = 0
       OR position('''PENDING''' IN v_def) = 0 THEN
        RAISE EXCEPTION '088 POST: execute_settlement is not an instruction-only implementation';
    END IF;
    IF position('CONTRACT_NOT_COMPLETED' IN v_def) = 0 THEN
        RAISE EXCEPTION '088 POST: D-I6-02 contract gate missing from execute_settlement';
    END IF;
    IF position('''ADMIN'', ''SUPER_ADMIN'', ''MODERATOR''' IN v_def) > 0 THEN
        RAISE EXCEPTION '088 POST: MODERATOR remains in the settlement path';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = 'execute_settlement'
          AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
    ) THEN
        RAISE EXCEPTION '088 POST: execute_settlement is not SECDEF with a pinned search_path';
    END IF;

    -- 6.2 Confirmation RPC exists, is SECDEF, service_role-only, and binds evidence.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'confirm_settlement_via_webhook';
    IF v_def IS NULL THEN
        RAISE EXCEPTION '088 POST: confirm_settlement_via_webhook is absent';
    END IF;
    IF position('PROVIDER_REFERENCE_MISMATCH' IN v_def) = 0
       OR position('CONFIRMED_AMOUNT_MISMATCH' IN v_def) = 0
       OR position('CONFIRMED_CURRENCY_MISMATCH' IN v_def) = 0
       OR position('CONFIRMED_RECIPIENT_MISMATCH' IN v_def) = 0
       OR position('PROVIDER_CONFIRMED' IN v_def) = 0
       OR position('FOR UPDATE' IN v_def) = 0 THEN
        RAISE EXCEPTION '088 POST: settlement confirmation evidence checks are incomplete';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = 'confirm_settlement_via_webhook'
          AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
    ) THEN
        RAISE EXCEPTION '088 POST: confirm_settlement_via_webhook is not SECDEF with a pinned search_path';
    END IF;
    IF has_function_privilege('anon', 'public.confirm_settlement_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.confirm_settlement_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)', 'EXECUTE')
       OR NOT has_function_privilege('service_role', 'public.confirm_settlement_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)', 'EXECUTE') THEN
        RAISE EXCEPTION '088 POST: settlement confirmation grants are not service_role-only';
    END IF;

    -- 6.3 Dispute decision must not write the escrow state.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'resolve_dispute_financial_outcome';
    IF v_def IS NULL OR position('settlement_instruction_required' IN v_def) = 0 THEN
        RAISE EXCEPTION '088 POST: dispute decision does not require a settlement instruction';
    END IF;
    IF position('UPDATE financial_schema.escrow_records' IN v_def) > 0
       OR position('v_target_state' IN v_def) > 0 THEN
        RAISE EXCEPTION '088 POST: dispute decision still asserts a release state';
    END IF;
    IF position('v_role NOT IN (''ADMIN'', ''SUPER_ADMIN'')' IN v_def) = 0 THEN
        RAISE EXCEPTION '088 POST: dispute financial role gate missing';
    END IF;

    -- 6.4 Closure guard and release guard are present.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'advance_escrow_state';
    IF v_def IS NULL
       OR position('RELEASE_NOT_CONFIRMED' IN v_def) = 0
       OR position('UNRESOLVED_SETTLEMENT_OBLIGATION' IN v_def) = 0
       OR position('UNRESOLVED_LEDGER_OBLIGATION' IN v_def) = 0 THEN
        RAISE EXCEPTION '088 POST: escrow release/closure finality guards are missing';
    END IF;
    IF has_function_privilege('anon', 'public.advance_escrow_state(uuid,varchar,uuid)', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.advance_escrow_state(uuid,varchar,uuid)', 'EXECUTE')
       OR has_function_privilege('service_role', 'public.advance_escrow_state(uuid,varchar,uuid)', 'EXECUTE') THEN
        RAISE EXCEPTION '088 POST: advance_escrow_state is directly executable by an API role';
    END IF;

    -- 6.5 create_settlement_request remains authenticated-only and dispute-aware.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'create_settlement_request';
    IF v_def IS NULL OR position('DISPUTE_NOT_DECIDED' IN v_def) = 0 THEN
        RAISE EXCEPTION '088 POST: create_settlement_request dispute gate missing';
    END IF;
    IF has_function_privilege('anon', 'public.create_settlement_request(uuid,varchar,varchar,numeric,uuid)', 'EXECUTE')
       OR has_function_privilege('service_role', 'public.create_settlement_request(uuid,varchar,varchar,numeric,uuid)', 'EXECUTE')
       OR NOT has_function_privilege('authenticated', 'public.create_settlement_request(uuid,varchar,varchar,numeric,uuid)', 'EXECUTE') THEN
        RAISE EXCEPTION '088 POST: create_settlement_request grants are not the intended set';
    END IF;

    -- 6.6 Protected I-6/I-7 definitions and ACLs must be byte-identical.
    FOR v_expected IN
        SELECT * FROM (VALUES
            ('approve_settlement', '762a6360e91aed28e439b78664ae74ea', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('confirm_payment_via_webhook', 'a0c707f6a7dadb96bf675837bf5025fe', 'db23e67d6fad77fdfa003856d807d6af'),
            ('initiate_payment_intent', 'a46b817f5b77e6afa99e64ad31a086f5', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('accept_and_finalize_contract', 'c32f0e9dda8457837c9a515a024eaffe', 'd1707186c8e5f1577bde2338d7541aec'),
            ('complete_contract', '587acdd250a4b7cc347fedd91321f736', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('get_escrow_with_details', 'a3612afc7e9858f365a7db3ac51b9c6c', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('update_platform_fee_config', 'b07ddb8422d658227283c8421f86ad1a', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('raise_dispute_hold', '30ada0881601c8b9cad81be14966386d', '5fc13192159b7c60c3a808895ae2c2c8')
        ) AS t(fn_name, def_hash, acl_hash)
    LOOP
        SELECT md5(pg_get_functiondef(p.oid)) INTO v_hash
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = v_expected.fn_name;
        IF v_hash IS DISTINCT FROM v_expected.def_hash THEN
            RAISE EXCEPTION '088 POST: protected function % definition changed', v_expected.fn_name;
        END IF;
        SELECT md5(COALESCE(p.proacl::text, '')) INTO v_hash
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = v_expected.fn_name;
        IF v_hash IS DISTINCT FROM v_expected.acl_hash THEN
            RAISE EXCEPTION '088 POST: protected function % ACL changed', v_expected.fn_name;
        END IF;
    END LOOP;

    -- 6.7 RLS and audit triggers remain enabled.
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.escrow_records'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.settlement_requests'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.financial_ledger_entries'::regclass) THEN
        RAISE EXCEPTION '088 POST: financial RLS is no longer enabled';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'financial_schema' AND c.relname = 'escrow_records'
          AND t.tgname = 'trg_escrow_records_financial_audit' AND t.tgenabled <> 'D'
    ) THEN
        RAISE EXCEPTION '088 POST: escrow financial audit trigger missing or disabled';
    END IF;
END
$fin01_post$;

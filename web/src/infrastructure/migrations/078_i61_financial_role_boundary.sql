-- NexCargo Migration 078 - I-6.1 financial role-boundary correction
--
-- Corrects public.execute_settlement() introduced by migration 076. The 076
-- implementation admitted MODERATOR to settlement execution. PROMPT 0 v1.3
-- ("Moderators - investigation only; no financial edits ... may not exercise
-- financial authority reserved to Admin or SUPER_ADMIN") and MOD-005 Sec.5.5
-- require that Moderators investigate and recommend but never execute a
-- financial outcome. Settlement execution is therefore reserved for the paying
-- party (booking shipper) and financial governance (ADMIN / SUPER_ADMIN).
--
-- This is a forward-only function replacement. The body matches the corrected
-- 076 definition except for the role allowlist; signature, SECURITY DEFINER,
-- pinned search_path, D-I6-02 contract gate, ledger/escrow behaviour and the
-- existing EXECUTE grants are preserved. No table, column, policy or grant is
-- modified.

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
    v_authoritative_amount DECIMAL(12,2);
    v_txn_ref TEXT;
    v_new_version INTEGER;
    v_ledger_entries INTEGER := 0;
    v_target_state VARCHAR;
    v_role TEXT;
BEGIN
    -- Step 1: Authenticate caller
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    -- Step 2: Lock settlement request
    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE id = p_settlement_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_settlement.id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_FOUND: settlement request % not found', p_settlement_id;
    END IF;

    -- Duplicate-safe execution: an EXECUTED settlement is a successful replay.
    -- Returning before any financial write prevents a second ledger/escrow effect.
    IF v_settlement.approval_status = 'EXECUTED' THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'settlement_already_executed',
            'settlement_id', v_settlement.id::text,
            'escrow_id', v_settlement.escrow_id::text,
            'message', 'Settlement already EXECUTED. Returned idempotently.'
        );
    END IF;

    -- Validate approval status - ONLY APPROVED settlements may execute.
    IF v_settlement.approval_status <> 'APPROVED' THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_APPROVED: settlement request % is in status %, must be APPROVED before execution',
            p_settlement_id, v_settlement.approval_status;
    END IF;

    -- Step 3: Lock escrow record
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

    -- Step 4: Contract lifecycle precondition (D-I6-02 / I-6.1)
    -- This gate runs BEFORE any ledger insert, settlement update or escrow advance.
    SELECT * INTO v_contract
    FROM logistics_schema.contracts
    WHERE id = v_escrow.contract_id
      AND is_deleted = FALSE
    FOR UPDATE;

    IF v_contract.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: settlement request % references escrow % but no contract exists',
            v_settlement.id, v_escrow.id;
    END IF;

    IF v_contract.acceptance_status <> 'COMPLETED' THEN
        RAISE EXCEPTION 'CONTRACT_NOT_COMPLETED: settlement execution requires contracts.acceptance_status = COMPLETED, got % for settlement %',
            v_contract.acceptance_status, v_settlement.id;
    END IF;

    -- Step 4b: Resolve the exact shipper from escrow -> contract -> booking.
    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references booking % that does not exist',
            v_contract.id, v_contract.booking_id;
    END IF;

    v_shipper_id := v_booking.shipper_id;

    -- Step 4b-ii: Authorize the caller at the financial boundary. Any
    -- authenticated user could otherwise invoke this SECDEF function directly.
    -- Settlement execution is reserved for the paying party (booking shipper) or
    -- financial governance (ADMIN / SUPER_ADMIN). MODERATOR is deliberately
    -- excluded: PROMPT 0 v1.3 and MOD-005 Sec.5 hold that a Moderator investigates
    -- and recommends but may not exercise financial authority reserved to Admin
    -- or SUPER_ADMIN. The NULL-safe COALESCE prevents a NULL role predicate from
    -- silently authorizing the call (the same class of defect corrected in
    -- complete_contract).
    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');
    IF NOT COALESCE(
           v_caller = v_shipper_id
        OR v_role IN ('ADMIN', 'SUPER_ADMIN'),
        FALSE) THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorized to execute settlement %', p_settlement_id;
    END IF;

    -- Step 4c: Escrow must be in a releasable state. Settlement never forces an
    -- escrow transition from a funded-but-unlocked or disputed state.
    IF v_escrow.state NOT IN ('FUNDS_LOCKED', 'RELEASE_ELIGIBLE', 'PARTIAL_RELEASE') THEN
        RAISE EXCEPTION 'ESCROW_NOT_RELEASABLE: escrow % is in state %, settlement requires FUNDS_LOCKED, RELEASE_ELIGIBLE or PARTIAL_RELEASE',
            v_escrow.id, v_escrow.state;
    END IF;

    -- Step 5: Use AUTHORITY amount from escrow - NEVER trust client input
    -- The settlement_amount from the request is advisory; the authoritative
    -- available amount comes from the escrow record.
    -- F-01: v_authoritative_amount is declared at function scope (not in a nested
    -- block), because it is used after this point and in the final RETURN.
    IF v_settlement.settlement_type = 'FULL' THEN
        v_authoritative_amount := v_escrow.amount;
    ELSE
        IF v_settlement.settlement_amount > v_escrow.amount THEN
            RAISE EXCEPTION 'SETTLEMENT_EXCEEDS_ESCROW: requested % exceeds escrow amount %',
                v_settlement.settlement_amount, v_escrow.amount;
        END IF;
        v_authoritative_amount := v_settlement.settlement_amount;
    END IF;

    IF v_authoritative_amount IS NULL OR v_authoritative_amount <= 0 THEN
        RAISE EXCEPTION 'INVALID_SETTLEMENT_AMOUNT: authoritative amount must be positive';
    END IF;

    -- Step 6: Calculate platform fee from authoritative amount
    -- Fee is percentage-based, configured in platform_fee_config; 5% is the
    -- documented fallback when no active configuration row exists.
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

    -- Step 7: Generate unique transaction reference
    v_txn_ref := 'TXN-STL-' || p_settlement_id::text;

    -- Step 8: Create immutable double-entry ledger entries (4 entries: fee pair
    -- and payout pair). The fee pair is omitted only when the configured fee is
    -- exactly zero, because ledger amounts must be positive.
    IF v_platform_fee > 0 THEN
        INSERT INTO financial_schema.financial_ledger_entries (
            transaction_reference, entry_sequence, debit_credit_type,
            amount, currency, source, destination, entry_type,
            reconciliation_status, created_by, correlation_id
        ) VALUES
        (v_txn_ref, 1, 'DEBIT', v_platform_fee, v_escrow.currency,
         'AVAILABLE_FUNDS_' || v_escrow.id::text, 'PLATFORM_FEE_ACCOUNT', 'FEE',
         'ALIGNED', v_caller, p_correlation_id),
        (v_txn_ref, 2, 'CREDIT', v_platform_fee, v_escrow.currency,
         'PLATFORM_FEE_ACCOUNT', 'PLATFORM_REVENUE_' || v_escrow.currency, 'FEE',
         'ALIGNED', v_caller, p_correlation_id);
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
         'ALIGNED', v_caller, p_correlation_id),
        (v_txn_ref, 4, 'CREDIT', v_transporter_payout, v_escrow.currency,
         'TRANSPORTER_PAYABLE_' || v_escrow.id::text, 'EXTERNAL_SETTLEMENT_' || v_escrow.currency, 'SETTLEMENT',
         'ALIGNED', v_caller, p_correlation_id);
        v_ledger_entries := v_ledger_entries + 2;
    END IF;

    -- Step 9: Advance escrow through the authoritative state machine.
    -- FUNDS_LOCKED cannot jump straight to RELEASED/PARTIAL_RELEASE; it must
    -- first become RELEASE_ELIGIBLE (F-12.1). The final step is then idempotent
    -- for a PARTIAL_RELEASE -> PARTIAL_RELEASE replay.
    IF v_escrow.state = 'FUNDS_LOCKED' THEN
        PERFORM public.advance_escrow_state(v_escrow.id, 'RELEASE_ELIGIBLE', p_correlation_id);
    END IF;

    v_target_state := CASE
        WHEN v_settlement.settlement_type IN ('MILESTONE', 'REFUND') THEN 'PARTIAL_RELEASE'
        ELSE 'RELEASED'
    END;

    PERFORM public.advance_escrow_state(v_escrow.id, v_target_state, p_correlation_id);

    -- Step 10: Mark the settlement EXECUTED only after all financial work above
    -- has succeeded. Any failure rolls the whole transaction back.
    v_new_version := COALESCE(v_settlement.version, 1) + 1;
    UPDATE financial_schema.settlement_requests
    SET approval_status = 'EXECUTED',
        updated_at = now(),
        version = v_new_version,
        updated_by = v_caller
    WHERE id = p_settlement_id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'settlement_executed',
        'settlement_id', v_settlement.id::text,
        'escrow_id', v_escrow.id::text,
        'contract_id', v_contract.id::text,
        'shipper_id', COALESCE(v_shipper_id::text, ''),
        'authoritative_amount', v_authoritative_amount,
        'platform_fee', v_platform_fee,
        'transporter_payout', v_transporter_payout,
        'currency', v_escrow.currency,
        'fee_percentage', COALESCE(v_fee_config.fee_percentage, 5.00),
        'escrow_state_after', v_target_state,
        'transaction_reference', v_txn_ref,
        'ledger_entries_created', v_ledger_entries,
        'message', 'Settlement executed. Fees calculated. Ledger entries created. Escrow state advanced.'
    );
END;
$function$;

-- Re-assert the grant containment (unchanged from 076 Section 6).
REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) TO authenticated;

DO $i61_role_boundary_post$
DECLARE
  v_def TEXT;
BEGIN
  SELECT pg_get_functiondef(p.oid) INTO v_def
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'execute_settlement';

  IF v_def IS NULL THEN
    RAISE EXCEPTION '078 POST: public.execute_settlement is absent';
  END IF;
  IF position('''ADMIN'', ''SUPER_ADMIN'', ''MODERATOR''' in v_def) > 0 THEN
    RAISE EXCEPTION '078 POST: Moderator remains in the settlement authorization path';
  END IF;
  IF position('OR v_role IN (''ADMIN'', ''SUPER_ADMIN'')' in v_def) = 0 THEN
    RAISE EXCEPTION '078 POST: ADMIN/SUPER_ADMIN financial authority missing';
  END IF;
  IF position('CONTRACT_NOT_COMPLETED' in v_def) = 0 THEN
    RAISE EXCEPTION '078 POST: D-I6-02 contract gate missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'execute_settlement'
      AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
  ) THEN
    RAISE EXCEPTION '078 POST: execute_settlement is not SECDEF with the pinned search_path';
  END IF;
  IF has_function_privilege('anon','public.execute_settlement(uuid,uuid)','EXECUTE')
     OR has_function_privilege('service_role','public.execute_settlement(uuid,uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.execute_settlement(uuid,uuid)','EXECUTE') THEN
    RAISE EXCEPTION '078 POST: execute_settlement EXECUTE grants are not the intended set';
  END IF;
END
$i61_role_boundary_post$;
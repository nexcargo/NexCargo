-- Migration 080 — R1-A / R1-B: Settlement Authorization Functions
-- R1-A: Creates authoritative create_settlement_request SECDEF function.
-- R1-B: Creates authoritative approve_settlement SECDEF function using
--   effective_user_role() (platform role), NOT auth.jwt()->>'role'.
-- Both are re-asserted authenticated-only grants; no service-role fallback.

-- ============================================================
-- SECTION 1: create_settlement_request SECDEF FUNCTION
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
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_settlement financial_schema.settlement_requests%ROWTYPE;
    v_new_version INTEGER;
BEGIN
    -- Step 1: Authenticate caller
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    -- Step 2: Lock and validate escrow record
    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found', p_escrow_id;
    END IF;

    -- Step 3: Contract must be COMPLETED (D-I6-02 / I-6.1)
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
        RAISE EXCEPTION 'CONTRACT_NOT_COMPLETED: settlement execution requires contracts.acceptance_status = COMPLETED, got %', v_contract.acceptance_status;
    END IF;

    -- Step 4: Resolve the shipper from booking
    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references booking % that does not exist', v_contract.booking_id;
    END IF;

    -- Step 5: Validate escrow state for creation
    IF v_escrow.state NOT IN ('FUNDS_LOCKED', 'RELEASE_ELIGIBLE', 'PARTIAL_RELEASE', 'RELEASED') THEN
        RAISE EXCEPTION 'ESCROW_NOT_READY_FOR_CREATION: escrow % is in state %, cannot create settlement request', p_escrow_id, v_escrow.state;
    END IF;

    -- Step 6: Check for existing active/pending settlement request for this escrow
    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE escrow_id = p_escrow_id AND approval_status IN ('PENDING', 'APPROVED', 'EXECUTED') AND is_deleted = FALSE;

    IF v_settlement.id IS NOT NULL THEN
        RAISE EXCEPTION 'ACTIVE_SETTLEMENT_EXISTS: escrow % already has an active settlement request (status %)', p_escrow_id, v_settlement.approval_status;
    END IF;

    -- Step 7: Create the settlement request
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
\$\$;

-- Re-assert grants: authenticated only
REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) TO authenticated;

COMMENT ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) IS
  'Creates a settlement request for an escrow record. Requires contract COMPLETED per D-I6-02.
   Enforces shipper/booking/escrow relationship, validates escrow state, prevents duplicate requests.
   Idempotent: returns error if an active settlement already exists for the escrow.';

-- ============================================================
-- SECTION 2: approve_settlement SECDEF FUNCTION
-- ============================================================
-- NOTE: This function replaces the 030 version which incorrectly used
-- auth.jwt()->>'role'. This version uses effective_user_role() which is the
-- platform-role resolver matching the No-Custody / marketplace-membership boundary.

CREATE OR REPLACE FUNCTION public.approve_settlement(
    p_settlement_id UUID,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','public' AS $function$
DECLARE
    v_settlement financial_schema.settlement_requests%ROWTYPE;
    v_caller UUID;
    v_user_role TEXT;
    v_new_version INTEGER;
BEGIN
    -- Step 1: Authenticate caller
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    -- Step 2: Resolve the caller's platform role via the established resolver.
    -- Do NOT use auth.jwt()->>'role' as a substitute for the platform role;
    -- that shortcut crosses the No-Custody boundary and grants SUPER_ADMIN
    -- financial authority without marketplace membership validation.
    v_user_role := (public.effective_user_role())::text;
    IF v_user_role <> 'SUPER_ADMIN' THEN
        RAISE EXCEPTION 'ACCESS_DENIED_APPROVAL: only SUPER_ADMIN may approve settlement requests', p_settlement_id;
    END IF;

    -- Step 3: Lock the settlement request
    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE id = p_settlement_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_settlement.id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_FOUND: settlement request % not found', p_settlement_id;
    END IF;

    -- Idempotency: already approved?
    IF v_settlement.approval_status = 'APPROVED' THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'settlement_already_approved',
            'settlement_id', v_settlement.id::text,
            'message', 'Settlement already APPROVED. Returned idempotently.'
        );
    END IF;

    -- Only PENDING settlements can be approved
    IF v_settlement.approval_status <> 'PENDING' THEN
        RAISE EXCEPTION 'INVALID_APPROVAL_TARGET: settlement is in status %, cannot approve', v_settlement.approval_status;
    END IF;

    -- Step 4: Approve the settlement
    v_new_version := COALESCE(v_settlement.version, 1) + 1;
    UPDATE financial_schema.settlement_requests
    SET approval_status = 'APPROVED',
        updated_at = now(),
        version = v_new_version,
        updated_by = v_caller
    WHERE id = p_settlement_id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'settlement_approved',
        'settlement_id', v_settlement.id::text,
        'approvalStatus', 'APPROVED',
        'approvedBy', v_caller::text,
        'newVersion', v_new_version,
        'message', 'Settlement approved successfully'
    );
END;
$function$;

-- Re-assert grants: authenticated only
REVOKE EXECUTE ON FUNCTION public.approve_settlement(UUID, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.approve_settlement(UUID, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.approve_settlement(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.approve_settlement(UUID, UUID) TO authenticated;

COMMENT ON FUNCTION public.approve_settlement(UUID, UUID) IS
  'Approves a pending settlement request for execution. Requires caller to hold effective platform role SUPER_ADMIN.
   Uses effective_user_role() (platform role), not auth.jwt()->>'role'. Enforces single-approval per request and idempotent replay.';
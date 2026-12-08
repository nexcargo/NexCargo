-- ============================================================================
-- NexCargo Migration 095 - I-7 WS1 Settlement Caller Scope Hardening
--
-- Authority: LA authorization for I-7 Workstream 1 (financial integrity,
--            reproducibility and recovery). Development project only.
--
-- PURPOSE
--   create_settlement_request() already enforced contract completion, escrow
--   state and the DISPUTE_HOLD governance guard, and its ACL was already
--   authenticated-only (no PUBLIC/anon). It did NOT verify that the caller owns
--   the escrow. Any authenticated participant could therefore create a PENDING
--   settlement request against another participant's escrow.
--
--   A PENDING request still requires SUPER_ADMIN approval and provider
--   confirmation before any funds move, so this is not a fund-movement defect.
--   It is a request-integrity/authorization defect and is closed here: the
--   booking shipper or ADMIN/SUPER_ADMIN may create, matching the route's
--   settlement_create RBAC and execute_settlement()'s caller check.
--
-- NON-GOALS
--   No approval, execution or confirmation semantics change. No protected
--   I-6/I-7 pinned function is redefined. No provider is activated.
--
-- ROLLBACK (forward-only, only with LA authorization): restore the 094/088
-- version of create_settlement_request; drop nothing else (this migration
-- creates no objects).
-- ============================================================================

DO $i7ws1_095_pre$
BEGIN
    IF to_regprocedure('public.create_settlement_request(uuid,varchar,varchar,numeric,uuid)') IS NULL THEN
        RAISE EXCEPTION '095 PRE: create_settlement_request is absent';
    END IF;
END
$i7ws1_095_pre$;

CREATE OR REPLACE FUNCTION public.create_settlement_request(
    p_escrow_id UUID,
    p_trigger_event VARCHAR,
    p_settlement_type VARCHAR,
    p_settlement_amount NUMERIC,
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
    v_settlement financial_schema.settlement_requests%ROWTYPE;
    v_new_version INTEGER;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    IF UPPER(COALESCE(p_settlement_type, '')) = 'REFUND' THEN
        RAISE EXCEPTION 'REFUND_REQUIRES_DEDICATED_WORKFLOW: refunds must be created through create_refund_request()';
    END IF;
    IF UPPER(COALESCE(p_settlement_type, '')) NOT IN ('FULL', 'MILESTONE') THEN
        RAISE EXCEPTION 'INVALID_SETTLEMENT_TYPE: % is not a supported settlement type', p_settlement_type;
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

    -- I-7 WS1: the caller must be the booking shipper or governance. This
    -- mirrors execute_settlement() and the settlement_create RBAC resource.
    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');
    IF NOT COALESCE(
           v_caller = v_booking.shipper_id
        OR v_role IN ('ADMIN', 'SUPER_ADMIN'),
        FALSE) THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorized to create settlement for escrow %', p_escrow_id;
    END IF;

    IF v_escrow.state NOT IN ('FUNDS_LOCKED', 'RELEASE_ELIGIBLE', 'PARTIAL_RELEASE', 'DISPUTE_HOLD') THEN
        RAISE EXCEPTION 'ESCROW_NOT_READY_FOR_CREATION: escrow % is in state %, cannot create settlement request', p_escrow_id, v_escrow.state;
    END IF;

    IF v_escrow.state = 'DISPUTE_HOLD' THEN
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
        UPPER(p_settlement_type), p_settlement_amount, v_caller, p_correlation_id, v_new_version, FALSE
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

REVOKE ALL ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) TO authenticated;

COMMENT ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) IS
  'I-7 WS1: creates a PENDING settlement request. Contract must be COMPLETED. Caller must be the booking shipper or ADMIN/SUPER_ADMIN. DISPUTE_HOLD requires governance plus a recorded financial decision. No funds move.';

DO $i7ws1_095_post$
DECLARE
    v_def TEXT;
BEGIN
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'create_settlement_request';

    IF v_def IS NULL THEN
        RAISE EXCEPTION '095 POST: create_settlement_request is absent';
    END IF;
    IF position('not authorized to create settlement' IN v_def) = 0 THEN
        RAISE EXCEPTION '095 POST: caller-scope guard is missing';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = 'create_settlement_request'
          AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
    ) THEN
        RAISE EXCEPTION '095 POST: create_settlement_request is not SECDEF with pinned search_path';
    END IF;
    IF NOT has_function_privilege('authenticated','public.create_settlement_request(uuid,varchar,varchar,numeric,uuid)','EXECUTE')
       OR has_function_privilege('anon','public.create_settlement_request(uuid,varchar,varchar,numeric,uuid)','EXECUTE')
       OR has_function_privilege('public','public.create_settlement_request(uuid,varchar,varchar,numeric,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '095 POST: create_settlement_request grants are not authenticated-only';
    END IF;
END
$i7ws1_095_post$;

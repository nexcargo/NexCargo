-- NexCargo Migration 076 — Contract Completion & Settlement Enforcement (I-6.1)
-- Authorized by: Lead Architect I-6.1 consolidated corrective directive
-- Decisions: D-I6-01 (ACTIVE -> COMPLETED after delivery + verified POD) and
--            D-I6-02 (settlement execution prohibited unless contract COMPLETED).
--
-- Purpose:
--   (1) Add a truthful completed_at timestamp to logistics_schema.contracts.
--   (2) Create public.complete_contract() SECDEF: authorized completion only,
--       both party signatures verified from persisted acceptance evidence,
--       exact contract/booking/tracking/POD relationship, idempotent replay,
--       preserved correlation_id, audit trail.
--   (3) Restore the C4 financial-execution dependencies that migration 030
--       would have provided but which are absent live (platform_fee_config,
--       advance_escrow_state) and reconcile the live ledger sequence CHECK
--       with the 4-entry settlement ledger.
--   (4) Create public.execute_settlement() SECDEF with the authoritative
--       COMPLETED-contract gate (D-I6-02) before any financial mutation,
--       valid escrow state transitions, and duplicate-safe execution.
--
-- Migration 030 is HISTORICAL and was never applied live (see 046:42-48 and
-- 055:108-114). This file therefore carries the authoritative forward
-- definitions instead of replaying it. Only the two objects execute_settlement
-- actually needs are restored, with the defects corrected below.

-- ============================================================
-- SECTION 1: Add completed_at column to contracts
-- ============================================================
-- F-03: completed_at must represent the moment a contract actually transitioned to
-- COMPLETED. It is therefore nullable and has NO default: a newly created or still
-- ACTIVE contract has no completion timestamp, and a row only receives one when
-- complete_contract() performs the ACTIVE -> COMPLETED transition.
ALTER TABLE logistics_schema.contracts
  ADD COLUMN IF NOT EXISTS completed_at TIMESTAMPTZ;

-- Repair an earlier/defaulted definition if this migration is re-run against a
-- database where the column was created as NOT NULL DEFAULT now() (which would
-- have stamped migration time or contract creation time on non-completed rows).
ALTER TABLE logistics_schema.contracts
  ALTER COLUMN completed_at DROP DEFAULT;

ALTER TABLE logistics_schema.contracts
  ALTER COLUMN completed_at DROP NOT NULL;

-- Clear any timestamp that does not represent an actual completion.
UPDATE logistics_schema.contracts
SET completed_at = NULL
WHERE acceptance_status <> 'COMPLETED'
  AND completed_at IS NOT NULL;

-- Index used for completed-contract queries; partial because only completed
-- contracts carry a timestamp.
CREATE INDEX IF NOT EXISTS idx_contracts_completed_at
  ON logistics_schema.contracts(completed_at)
  WHERE completed_at IS NOT NULL;

-- ============================================================
-- SECTION 2: Create public.complete_contract() SECDEF
-- ============================================================
DROP FUNCTION IF EXISTS public.complete_contract(UUID, UUID);

CREATE OR REPLACE FUNCTION public.complete_contract(
    p_contract_id UUID,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','public' AS $function$
DECLARE
    v_caller UUID;
    v_contract_row logistics_schema.contracts%ROWTYPE;
    v_booking_row logistics_schema.bookings%ROWTYPE;
    v_tracking_row logistics_schema.shipment_tracking_records%ROWTYPE;
    v_pod_row logistics_schema.proof_of_delivery%ROWTYPE;
    v_tracking_count INTEGER;
    v_pod_count INTEGER;
    v_role TEXT;
    v_authorized BOOLEAN := FALSE;
BEGIN
    -- Step 1: Authenticate caller
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    -- Step 2: Lock contract row for atomic update and read all needed data
    SELECT * INTO v_contract_row
    FROM logistics_schema.contracts
    WHERE id = p_contract_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_contract_row.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: contract % not found or deleted', p_contract_id;
    END IF;

    -- Step 3: Establish the caller's actual relationship to the contract and
    -- booking (F-07). auth.uid() alone is never sufficient. Authorized callers:
    --   * either booking party (shipper or transporter) - the contract is theirs;
    --   * governance/operational verification roles (MODERATOR/ADMIN/SUPER_ADMIN);
    --   * an active Transporter delegate holding the tracking_update scope for the
    --     booking's transporter (the same delegation model that authorizes the
    --     tracking status path in migration 045/066).
    SELECT * INTO v_booking_row
    FROM logistics_schema.bookings
    WHERE id = v_contract_row.booking_id AND is_deleted = FALSE;

    IF v_booking_row.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: contract % not found or deleted', p_contract_id;
    END IF;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role());

    -- NULL-safety (F-07): boolean OR with a NULL role predicate yields NULL, and
    -- PL/pgSQL treats IF NULL as false — which would silently authorize an
    -- unrelated caller. Coalesce the whole predicate to FALSE.
    v_authorized := COALESCE(
          (v_caller = v_booking_row.shipper_id)
       OR (v_caller = v_booking_row.transporter_id)
       OR (v_role IN ('ADMIN', 'SUPER_ADMIN', 'MODERATOR'))
       OR (logistics_schema.delegated_principal() = v_booking_row.transporter_id
           AND public.has_operational_scope('tracking_update')),
       FALSE);

    IF NOT v_authorized THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorized to complete contract %', p_contract_id;
    END IF;

    -- Step 4: Idempotency guard — a repeat call for an already-completed contract.
    -- This MUST precede the ACTIVE precondition: after the first successful call the
    -- contract is COMPLETED, so a replay (or a concurrent caller that acquired the
    -- row lock after the first commit) would otherwise be rejected as CONTRACT_NOT_ACTIVE.
    -- Returning here does not change completed_at or version, so the original completion
    -- timestamp is preserved.
    IF v_contract_row.acceptance_status = 'COMPLETED' THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'contract_already_completed',
            'contract_id', p_contract_id,
            'completed_at', v_contract_row.completed_at,
            'version', v_contract_row.version,
            'correlation_id', v_contract_row.correlation_id,
            'message', 'Contract already COMPLETED. Returned idempotently.'
        );
    END IF;

    -- Step 5: Verify contract is currently ACTIVE — only ACTIVE contracts may complete
    IF v_contract_row.acceptance_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'CONTRACT_NOT_ACTIVE: contract % is in status %, cannot complete',
            p_contract_id, v_contract_row.acceptance_status;
    END IF;

    -- Step 6: Verify BOTH required party signatures from persisted acceptance
    -- evidence (F-07). num_signatories/digital_signature_status are derived
    -- counters and are checked as corroboration, not as the proof itself.
    IF v_contract_row.shipper_accepted_at IS NULL
       OR v_contract_row.transporter_accepted_at IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_SIGNATURES_INCOMPLETE: contract % is missing a persisted shipper or transporter acceptance',
            p_contract_id;
    END IF;

    IF v_contract_row.num_signatories < 2
       OR v_contract_row.digital_signature_status <> 'EXECUTED' THEN
        RAISE EXCEPTION 'CONTRACT_SIGNATURES_INCOMPLETE: contract % has num_signatories=%, digital_signature_status=%',
            p_contract_id, v_contract_row.num_signatories, v_contract_row.digital_signature_status;
    END IF;

    -- Step 7: Resolve the exact tracking record for this contract and booking
    -- (F-09). A tracking row belongs when its booking matches and it is either
    -- linked to this contract or has no contract link yet (the initial handoff
    -- record). Multiple candidates are rejected rather than selected with LIMIT 1.
    SELECT COUNT(*) INTO v_tracking_count
    FROM logistics_schema.shipment_tracking_records
    WHERE booking_id = v_booking_row.id
      AND is_deleted = FALSE
      AND (contract_id = p_contract_id OR contract_id IS NULL);

    IF v_tracking_count = 0 THEN
        RAISE EXCEPTION 'CONTRACT_NO_TRACKING_RECORD: contract % has booking % with no linked tracking record',
            p_contract_id, v_booking_row.id;
    END IF;

    IF v_tracking_count > 1 THEN
        RAISE EXCEPTION 'CONTRACT_AMBIGUOUS_TRACKING: contract % has % candidate tracking records for booking %',
            p_contract_id, v_tracking_count, v_booking_row.id;
    END IF;

    SELECT * INTO v_tracking_row
    FROM logistics_schema.shipment_tracking_records
    WHERE booking_id = v_booking_row.id
      AND is_deleted = FALSE
      AND (contract_id = p_contract_id OR contract_id IS NULL);

    IF v_tracking_row.status <> 'DELIVERED' THEN
        RAISE EXCEPTION 'CONTRACT_SHIPMENT_NOT_DELIVERED: contract % linked to shipment status %',
            p_contract_id, v_tracking_row.status;
    END IF;

    -- Step 8: Resolve the exact VERIFIED POD for this tracking record and booking
    -- (F-09). Exactly one verified POD is required; zero or multiple are rejected.
    SELECT COUNT(*) INTO v_pod_count
    FROM logistics_schema.proof_of_delivery
    WHERE tracking_id = v_tracking_row.id
      AND booking_id = v_booking_row.id
      AND verification_status = 'VERIFIED';

    IF v_pod_count = 0 THEN
        RAISE EXCEPTION 'CONTRACT_POD_NOT_VERIFIED: contract % linked to tracking % with no verified POD',
            p_contract_id, v_tracking_row.id;
    END IF;

    IF v_pod_count > 1 THEN
        RAISE EXCEPTION 'CONTRACT_AMBIGUOUS_POD: contract % has % verified PODs for tracking %',
            p_contract_id, v_pod_count, v_tracking_row.id;
    END IF;

    SELECT * INTO v_pod_row
    FROM logistics_schema.proof_of_delivery
    WHERE tracking_id = v_tracking_row.id
      AND booking_id = v_booking_row.id
      AND verification_status = 'VERIFIED';

    -- Step 9: Persist COMPLETED state atomically. correlation_id is preserved
    -- when the caller supplies none (F-12.2): a completion must never erase the
    -- correlation that binds the contract to its earlier lifecycle.
    UPDATE logistics_schema.contracts
    SET acceptance_status = 'COMPLETED',
        completed_at = now(),
        updated_at = now(),
        version = COALESCE(v_contract_row.version, 1) + 1,
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, v_contract_row.correlation_id)
    WHERE id = p_contract_id
      AND is_deleted = FALSE
      AND version = COALESCE(v_contract_row.version, 0)
    RETURNING * INTO v_contract_row;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CONTRACT_VERSION_MISMATCH: contract % version changed during completion, retry', p_contract_id;
    END IF;

    -- Step 10: Durable audit trace for the business transition. Financial tables
    -- already have trigger-based audit (migration 052); contracts are a logistics
    -- business object and are recorded explicitly here.
    IF to_regclass('compliance_schema.audit_logs') IS NOT NULL THEN
        INSERT INTO compliance_schema.audit_logs (
            action, resource_type, resource_id, user_id, result, correlation_id
        ) VALUES (
            'COMPLETE ON contracts',
            'logistics_schema.contracts',
            p_contract_id,
            v_caller,
            'SUCCESS',
            v_contract_row.correlation_id
        );
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'contract_completed',
        'contract_id', p_contract_id,
        'booking_id', v_booking_row.id,
        'tracking_id', v_tracking_row.id,
        'pod_id', v_pod_row.id,
        'completed_at', v_contract_row.completed_at,
        'previous_status', 'ACTIVE',
        'new_status', 'COMPLETED',
        'version', v_contract_row.version,
        'correlation_id', v_contract_row.correlation_id,
        'updated_by', v_caller::text,
        'message', 'Contract completed: acceptance_status=COMPLETED, completed_at persisted'
    );
END;
$function$;

-- ============================================================
-- SECTION 3: SECDEF authorization grants for complete_contract
-- ============================================================
REVOKE EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) TO authenticated;

COMMENT ON FUNCTION public.complete_contract(UUID, UUID) IS
  'Completes a logistics_schema.contract from ACTIVE to COMPLETED.
   Authorization: booking party, governance verification role, or active Transporter delegate.
   Preconditions: ACTIVE status, both persisted party acceptances, num_signatories>=2,
   digital_signature_status=EXECUTED, exactly one DELIVERED tracking record and exactly
   one VERIFIED POD for this contract/booking. Persists completed_at. Idempotent.';

-- ============================================================
-- SECTION 3a: Atomic contract + tracking completion (I-6.1 lifecycle atomicity)
-- ============================================================
-- The application lifecycle transition "delivery confirmed" must move BOTH the
-- contract (ACTIVE -> COMPLETED) and its tracking record (DELIVERED -> COMPLETED).
-- Performing them as two independent RPC calls left a partial state if the second
-- failed (contract COMPLETED, tracking still DELIVERED) and could not be repaired
-- without a second workflow.
--
-- This composition runs inside ONE database transaction: complete_contract() retains
-- its full authoritative validation and the tracking mutation below is part of the
-- same call, so any failure rolls back the contract completion too. It is deliberately
-- a thin composition over the existing functions/tables, not a parallel workflow.
--
-- Authority: contract completion keeps its own rules (booking party / governance /
-- Transporter delegate). Advancing tracking is an operational tracking transition, so
-- the caller must ALSO hold tracking authority (Transporter party, DISPATCHER /
-- MODERATOR / ADMIN, or an active Transporter delegate with tracking_update scope).
-- A Shipper may complete its contract through complete_contract(), but this function
-- does not grant it tracking-status authority it does not otherwise hold.
DROP FUNCTION IF EXISTS public.complete_contract_with_tracking(UUID, UUID);

CREATE OR REPLACE FUNCTION public.complete_contract_with_tracking(
    p_contract_id UUID,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','public' AS $function$
DECLARE
    v_caller UUID;
    v_contract_row logistics_schema.contracts%ROWTYPE;
    v_booking_row logistics_schema.bookings%ROWTYPE;
    v_tracking_row logistics_schema.shipment_tracking_records%ROWTYPE;
    v_tracking_count INTEGER;
    v_role TEXT;
    v_result JSONB;
    v_tracking_completed BOOLEAN := FALSE;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    -- Resolve the contract/booking to evaluate tracking authority BEFORE the
    -- contract mutation, so an unauthorized tracking caller cannot complete the
    -- contract and then be refused the tracking half.
    SELECT * INTO v_contract_row
    FROM logistics_schema.contracts
    WHERE id = p_contract_id AND is_deleted = FALSE;

    IF v_contract_row.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: contract % not found or deleted', p_contract_id;
    END IF;

    SELECT * INTO v_booking_row
    FROM logistics_schema.bookings
    WHERE id = v_contract_row.booking_id AND is_deleted = FALSE;

    IF v_booking_row.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: contract % references missing booking', p_contract_id;
    END IF;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');

    IF NOT COALESCE(
          v_role IN ('ADMIN', 'SUPER_ADMIN', 'MODERATOR', 'DISPATCHER')
       OR v_caller = v_booking_row.transporter_id
       OR (logistics_schema.delegated_principal() = v_booking_row.transporter_id
           AND public.has_operational_scope('tracking_update')),
       FALSE) THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorized to complete tracking for contract %', p_contract_id;
    END IF;

    -- Step 1: contract completion (full validation, idempotent replay).
    v_result := public.complete_contract(p_contract_id, p_correlation_id);

    -- Step 2: resolve exactly one tracking record by the same rule complete_contract
    -- used, and lock it. Ambiguity fails closed.
    SELECT COUNT(*) INTO v_tracking_count
    FROM logistics_schema.shipment_tracking_records
    WHERE booking_id = v_booking_row.id
      AND is_deleted = FALSE
      AND (contract_id = p_contract_id OR contract_id IS NULL);

    IF v_tracking_count = 0 THEN
        RAISE EXCEPTION 'CONTRACT_NO_TRACKING_RECORD: contract % has booking % with no linked tracking record',
            p_contract_id, v_booking_row.id;
    END IF;

    IF v_tracking_count > 1 THEN
        RAISE EXCEPTION 'CONTRACT_AMBIGUOUS_TRACKING: contract % has % candidate tracking records for booking %',
            p_contract_id, v_tracking_count, v_booking_row.id;
    END IF;

    SELECT * INTO v_tracking_row
    FROM logistics_schema.shipment_tracking_records
    WHERE booking_id = v_booking_row.id
      AND is_deleted = FALSE
      AND (contract_id = p_contract_id OR contract_id IS NULL)
    FOR UPDATE;

    -- Step 3: advance tracking DELIVERED -> COMPLETED within this same transaction.
    -- An already-COMPLETED tracking record is an idempotent replay; any other state
    -- is inconsistent with a just-completed contract and fails closed (rolling back
    -- the contract mutation as well).
    IF v_tracking_row.status = 'COMPLETED' THEN
        RETURN v_result || jsonb_build_object(
            'tracking_id', v_tracking_row.id,
            'tracking_status', v_tracking_row.status,
            'tracking_completed', FALSE
        );
    END IF;

    IF v_tracking_row.status <> 'DELIVERED' THEN
        RAISE EXCEPTION 'CONTRACT_SHIPMENT_NOT_DELIVERED: contract % linked to shipment status %',
            p_contract_id, v_tracking_row.status;
    END IF;

    UPDATE logistics_schema.shipment_tracking_records
    SET status = 'COMPLETED',
        completed_at = now(),
        last_updated = now(),
        updated_at = now(),
        version = COALESCE(version, 1) + 1
    WHERE id = v_tracking_row.id
      AND is_deleted = FALSE
    RETURNING * INTO v_tracking_row;

    INSERT INTO logistics_schema.tracking_events (
        tracking_id, event_type, event_timestamp, source, state_from, state_to, metadata
    ) VALUES (
        v_tracking_row.id,
        'SHIPMENT_COMPLETED',
        now(),
        'MOD-003',
        'DELIVERED',
        'COMPLETED',
        jsonb_build_object(
            'caller_user_id', v_caller,
            'previous_status', 'DELIVERED',
            'contract_id', p_contract_id,
            'completed_via', 'complete_contract_with_tracking'
        )
    );

    v_tracking_completed := TRUE;

    RETURN v_result || jsonb_build_object(
        'tracking_id', v_tracking_row.id,
        'tracking_status', 'COMPLETED',
        'tracking_completed', v_tracking_completed
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.complete_contract_with_tracking(UUID, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.complete_contract_with_tracking(UUID, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.complete_contract_with_tracking(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.complete_contract_with_tracking(UUID, UUID) TO authenticated;

COMMENT ON FUNCTION public.complete_contract_with_tracking(UUID, UUID) IS
  'Atomic I-6.1 lifecycle completion: calls complete_contract() (full contract validation,
   idempotent) and advances the single linked tracking record DELIVERED -> COMPLETED plus
   its tracking event in the SAME transaction. Requires tracking authority in addition to
   contract-completion authority. Idempotent for an already-COMPLETED tracking record.';

-- ============================================================
-- SECTION 4: C4 financial-execution dependencies (forward restoration)
-- ============================================================
-- Migration 030 was never applied live. execute_settlement needs these two objects.
-- They are restored here with the defects that prevented 030 from running corrected.

-- ------------------------------------------------------------
-- 4.1 financial_schema.platform_fee_config
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS financial_schema.platform_fee_config (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  key VARCHAR(50) NOT NULL UNIQUE DEFAULT 'default_platform_fee',
  fee_percentage DECIMAL(5,2) NOT NULL DEFAULT 5.00 CHECK (fee_percentage >= 0 AND fee_percentage <= 50),
  currency VARCHAR(3) NOT NULL DEFAULT 'MZN',
  effective_from TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by UUID REFERENCES auth.users(id),
  updated_by UUID REFERENCES auth.users(id),
  correlation_id UUID,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  version INTEGER NOT NULL DEFAULT 1,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 030 declared created_by NOT NULL but then seeded it with gen_random_uuid(),
-- which cannot satisfy the auth.users foreign key. The system seed has no human
-- creator, so created_by is nullable (matching escrow_records' convention).
ALTER TABLE financial_schema.platform_fee_config
  ALTER COLUMN created_by DROP NOT NULL;

INSERT INTO financial_schema.platform_fee_config
  (key, fee_percentage, currency, effective_from, created_by)
SELECT 'default_platform_fee', 5.00, 'MZN', now(), NULL
WHERE NOT EXISTS (
  SELECT 1 FROM financial_schema.platform_fee_config
  WHERE key = 'default_platform_fee' AND is_deleted = FALSE
)
ON CONFLICT (key) DO NOTHING;

CREATE INDEX IF NOT EXISTS idx_platform_fee_config_key
  ON financial_schema.platform_fee_config(key, is_deleted);

ALTER TABLE financial_schema.platform_fee_config ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS platform_fee_config_super_admin ON financial_schema.platform_fee_config;
CREATE POLICY platform_fee_config_super_admin
  ON financial_schema.platform_fee_config
  FOR ALL
  USING (public.effective_user_role() = 'SUPER_ADMIN')
  WITH CHECK (public.effective_user_role() = 'SUPER_ADMIN');

DROP POLICY IF EXISTS platform_fee_config_read ON financial_schema.platform_fee_config;
CREATE POLICY platform_fee_config_read
  ON financial_schema.platform_fee_config
  FOR SELECT
  TO authenticated
  USING (auth.uid() IS NOT NULL);

-- Audit coverage per ESS-006:407 where the financial audit mechanism from 052
-- is present. Conditional so the migration remains applicable before 052.
DO $fee_audit$
BEGIN
  IF to_regprocedure('financial_schema.audit_financial_change()') IS NOT NULL THEN
    EXECUTE 'DROP TRIGGER IF EXISTS trg_platform_fee_config_financial_audit ON financial_schema.platform_fee_config';
    EXECUTE 'CREATE TRIGGER trg_platform_fee_config_financial_audit
               AFTER INSERT OR UPDATE OR DELETE ON financial_schema.platform_fee_config
               FOR EACH ROW EXECUTE FUNCTION financial_schema.audit_financial_change()';
  END IF;
END
$fee_audit$;

-- ------------------------------------------------------------
-- 4.2 public.advance_escrow_state()
-- ------------------------------------------------------------
-- Canonical escrow state machine per ESS-001F §5.5 / 030 Section 4. Corrections:
--   * same-state idempotency is evaluated before transition validation, so a
--     repeat RELEASED/PARTIAL_RELEASE call returns instead of raising;
--   * FUNDS_LOCKED -> RELEASED/PARTIAL_RELEASE remains invalid (settlement must
--     pass through RELEASE_ELIGIBLE, preserving the authoritative state machine);
--   * PARTIAL_RELEASE is no longer an unhandled dead state;
--   * the unreachable FAILED target (not a valid escrow state) is removed.
DROP FUNCTION IF EXISTS public.advance_escrow_state(UUID, VARCHAR, UUID);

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
    v_new_version INTEGER;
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

    -- Idempotency guard BEFORE transition validation: an already-satisfied target
    -- is a successful replay, including terminal states.
    IF v_row.state = p_target_state THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'escrow_state_already',
            'escrow_id', v_row.id::text,
            'state', p_target_state,
            'message', 'Escrow already in target state. Returned idempotently.'
        );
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

REVOKE EXECUTE ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) TO authenticated;

-- ------------------------------------------------------------
-- 4.3 Reconcile the live ledger sequence CHECK with the settlement ledger
-- ------------------------------------------------------------
-- 007 created CHECK (entry_sequence IN (1,2)) for the 2-entry payment ledger.
-- The authoritative C4 settlement ledger is a 4-entry double entry (fee pair +
-- payout pair), so sequences 1..4 must be permitted. This is strictly wider and
-- leaves the existing payment path (1,2) valid.
DO $ledger_seq$
BEGIN
  ALTER TABLE financial_schema.financial_ledger_entries
    DROP CONSTRAINT IF EXISTS financial_ledger_entries_entry_sequence_check;
  ALTER TABLE financial_schema.financial_ledger_entries
    ADD CONSTRAINT financial_ledger_entries_entry_sequence_check
    CHECK (entry_sequence BETWEEN 1 AND 4);
END
$ledger_seq$;

-- ------------------------------------------------------------
-- 4.4 Widen ledger source/destination references
-- ------------------------------------------------------------
-- 007 declared source/destination as VARCHAR(50), but the settlement ledger
-- identifies the funding account as 'AVAILABLE_FUNDS_<escrow uuid>' (16 + 36 =
-- 52 characters) and the transporter payable as 'TRANSPORTER_PAYABLE_<uuid>'
-- (22 + 36 = 58). PostgreSQL 17.11 rejects the insert with 22001 before any
-- ledger row can be written, so execute_settlement() could never succeed.
-- Widening preserves every existing value and the immutability of the ledger.
ALTER TABLE financial_schema.financial_ledger_entries
  ALTER COLUMN source TYPE VARCHAR(100);

ALTER TABLE financial_schema.financial_ledger_entries
  ALTER COLUMN destination TYPE VARCHAR(100);

-- ============================================================
-- SECTION 5: Create public.execute_settlement() SECDEF
-- ============================================================
DROP FUNCTION IF EXISTS public.execute_settlement(UUID, UUID);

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

    -- Validate approval status — ONLY APPROVED settlements may execute.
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
    -- excluded: PROMPT 0 v1.3 and MOD-005 §5 hold that a Moderator investigates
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

    -- Step 5: Use AUTHORITY amount from escrow — NEVER trust client input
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

-- ============================================================
-- SECTION 6: SECDEF authorization grants for execute_settlement
-- ============================================================
REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) TO authenticated;

COMMENT ON FUNCTION public.execute_settlement(UUID, UUID) IS
  'Executes an APPROVED settlement: verifies the associated contract is COMPLETED
   (D-I6-02) before any financial mutation, calculates the platform fee from
   authoritative escrow/contract data, writes the immutable 4-entry ledger,
   advances escrow via RELEASE_ELIGIBLE, and marks the settlement EXECUTED.
   Idempotent for already-EXECUTED settlements.';

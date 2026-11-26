-- Migration 079 — I-6.1 R-2 Event Delivery Durability
-- Authority: Lead Architect implementation authorization for R-2 (event delivery reliability).
--
-- PROBLEM (R-2):
-- complete_contract()/complete_contract_with_tracking() commit the business transition, and
-- the application publishes the contractCompleted event afterwards in a non-blocking
-- try/catch. A crash between COMMIT and publish loses the event permanently because nothing
-- was ever appended to analytics_schema.event_store. Consumer replay (060) cannot recover an
-- event that was never persisted.
--
-- CORRECTION (minimum safe, no new infrastructure):
-- 1. Append the contractCompleted event to analytics_schema.event_store INSIDE the same
--    transaction as the contract UPDATE. Persistence and the business transition commit or
--    roll back together, so a reported success always has durable event intent.
-- 2. Use a deterministic RFC 4122 v5 event id derived from the contract id. Completion is a
--    terminal, one-time transition, so the id is stable across retries and cannot collide
--    with another contract. ON CONFLICT (event_id) DO NOTHING keeps the append idempotent.
-- 3. Return event_id to the caller. The application publishes that exact id, so
--    append_platform_event() reports "already exists" and the EventBus dispatches the
--    already-persisted event instead of creating a duplicate row.
--
-- DELIBERATELY NOT DONE:
--   - No new table, worker, queue provider, cron job or external dependency.
--   - No change to event_store shape, RLS, grants, append-only trigger or consumer state.
--   - No new event type and no change to notification subscriptions
--     (contractCompleted remains unsubscribed by MOD-016; enabling it is a separate LA decision).
--   - complete_contract_with_tracking() is unchanged: it delegates to complete_contract(), so it
--     inherits the durable append and returns event_id through the merged jsonb result.
--
-- ROLLBACK (forward-only file; run manually only with LA authorization):
--   Restore complete_contract() from migration 076 (same body without the event append).
--
-- SECURITY DEFINER is retained; the append runs with the definer's table privileges. RLS on
-- analytics_schema.event_store is unchanged and remains owner-only for writes.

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
    -- R-2: deterministic identity for the durable contractCompleted intent.
    v_event_id UUID;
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

    -- R-2: completion is terminal, so contract id alone is a collision-safe event identity.
    v_event_id := extensions.uuid_generate_v5(
        '6ba7b810-9dad-11d1-80b4-00c04fd430c8'::uuid,
        'nexcargo:contractCompleted:' || p_contract_id::text
    );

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
    -- timestamp is preserved. R-2: the deterministic event_id is returned so the caller can
    -- dispatch the already-persisted event (or backfill it if this contract completed before 079).
    IF v_contract_row.acceptance_status = 'COMPLETED' THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'contract_already_completed',
            'contract_id', p_contract_id,
            'completed_at', v_contract_row.completed_at,
            'version', v_contract_row.version,
            'correlation_id', v_contract_row.correlation_id,
            'event_id', v_event_id,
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

    -- Step 9a (R-2): durable event intent in the SAME transaction. If this insert fails,
    -- the whole completion rolls back, so success can never be reported without intent.
    -- The payload shape matches InMemoryEventEmitter.createEvent()/the tracking orchestrator.
    INSERT INTO analytics_schema.event_store (
        event_id, event_type, "timestamp", source_module, aggregate_id, aggregate_ref,
        aggregate_type, payload, correlation_id, correlation_ref, causation_id,
        version, classification, criticality
    ) VALUES (
        v_event_id,
        'contractCompleted',
        v_contract_row.completed_at,
        'MOD-002',
        v_contract_row.id,
        v_contract_row.id::text,
        'Contract',
        jsonb_build_object(
            'contract_id', p_contract_id,
            'booking_id', v_booking_row.id,
            'tracking_id', v_tracking_row.id,
            'pod_id', v_pod_row.id,
            'completed_at', v_contract_row.completed_at,
            'completed_by', v_caller::text
        ),
        v_contract_row.correlation_id,
        v_contract_row.correlation_id::text,
        NULL,
        v_contract_row.version,
        'BUSINESS',
        'CRITICAL'
    )
    ON CONFLICT (event_id) DO NOTHING;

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
        'event_id', v_event_id,
        'message', 'Contract completed: acceptance_status=COMPLETED, completed_at persisted'
    );
END;
$function$;

-- Preserve the exact authorization boundary established by 076 (CREATE OR REPLACE keeps
-- the existing ACL, but re-assert it so this migration is self-contained and auditable).
REVOKE EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) TO authenticated;

COMMENT ON FUNCTION public.complete_contract(UUID, UUID) IS
  'Completes a logistics_schema.contract from ACTIVE to COMPLETED (migration 076 rules).
   R-2 (079): appends a deterministic contractCompleted event to analytics_schema.event_store
   in the same transaction and returns event_id for dispatch. Idempotent.';

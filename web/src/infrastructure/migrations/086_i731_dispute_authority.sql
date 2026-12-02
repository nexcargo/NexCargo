-- NexCargo Migration 086 - I-7.3.1 Dispute Authority & RBAC correction
--
-- Problem corrected (evidence gathered against the live development schema):
--   1. logistics_schema.dispute_cases has RLS policies but NO table privileges for
--      `authenticated`; every dispute API route therefore bypasses RLS with the
--      service-role client. Participant isolation was policy-only, never enforced.
--   2. POST /api/disputes/[id]/resolution used `disputes` + `update`, so once the
--      missing RBAC resource was registered it would admit MODERATOR to a financial
--      outcome. It also mutated financial_schema.escrow_records directly through the
--      service-role client, bypassing advance_escrow_state(), version locking, the
--      escrow audit trigger and any caller authority check.
--   3. A dispute case could be flipped to RESOLVED / given resolution metadata by a
--      non-decision-maker through the MODERATOR ALL RLS policy.
--
-- Governing authority:
--   PROMPT 0 v1.3 §PERMISSION RULES: "Moderators -> investigation only; no financial
--     edits ... may not exercise financial authority reserved to Admin or SUPER_ADMIN"
--     (ordinary investigation, evidence, findings, recommendation and non-financial
--     case handling preserved).
--   MOD-015 §4.2, §5.2, §7.3: initial review is a Moderator capacity; final resolution
--     with financial impact is decided by Admin within delegated authority or by
--     SUPER_ADMIN where ESS-001F §15.9 Tier 2 applies.
--   MOD-005 §4.4: "Only Admin ... or SUPER_ADMIN ... may resolve a dispute to a
--     financial outcome."
--
-- This migration does NOT redefine, replace or alter any I-6 / I-7 function
-- (execute_settlement, approve_settlement, create_settlement_request,
-- advance_escrow_state, confirm_payment_via_webhook, initiate_payment_intent, ...).
-- It adds one decision RPC, one decision-field guard trigger and the least-privilege
-- table grants the dispute routes need in order to run under RLS.

-- ============================================================
-- SECTION 0: Preconditions
-- ============================================================
DO $i731_pre$
BEGIN
  IF to_regclass('logistics_schema.dispute_cases') IS NULL THEN
    RAISE EXCEPTION '086 PRE: logistics_schema.dispute_cases is absent';
  END IF;
  IF to_regclass('financial_schema.escrow_records') IS NULL THEN
    RAISE EXCEPTION '086 PRE: financial_schema.escrow_records is absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'effective_user_role'
  ) THEN
    RAISE EXCEPTION '086 PRE: public.effective_user_role() is absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'advance_escrow_state'
  ) THEN
    RAISE EXCEPTION '086 PRE: public.advance_escrow_state() is absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'logistics_schema' AND table_name = 'dispute_cases'
      AND column_name = 'resolution_outcome'
  ) THEN
    RAISE EXCEPTION '086 PRE: dispute_cases.resolution_outcome is absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'logistics_schema' AND c.relname = 'dispute_cases' AND c.relrowsecurity
  ) THEN
    RAISE EXCEPTION '086 PRE: RLS is not enabled on logistics_schema.dispute_cases';
  END IF;
END
$i731_pre$;

-- ============================================================
-- SECTION 1: Least-privilege table grants for RLS-scoped dispute access
-- ============================================================
-- RLS already decides WHICH rows a participant/governance actor may see. Without the
-- table privileges below the policies can never apply for `authenticated`. DELETE is
-- deliberately not granted: dispute history is append/close, never destroy.
GRANT SELECT, INSERT, UPDATE ON logistics_schema.dispute_cases TO authenticated;

-- ============================================================
-- SECTION 2: Decision-field guard on dispute_cases
-- ============================================================
-- RLS still lets MODERATOR update a case (ordinary case handling). This trigger is the
-- database boundary that prevents the MODERATOR path from writing a financial decision:
-- resolution_outcome, decision_maker_id, decision_timestamp, or the transition into
-- RESOLVED. ADMIN/SUPER_ADMIN remain able to record the decision, and the decision
-- maker must be the authenticated caller (no attribution spoofing).
CREATE OR REPLACE FUNCTION logistics_schema.enforce_dispute_decision_authority()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_role TEXT;
  v_is_decision_write BOOLEAN := FALSE;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_is_decision_write := (
      NEW.resolution_outcome IS NOT NULL
      OR NEW.decision_maker_id IS NOT NULL
      OR NEW.decision_timestamp IS NOT NULL
      OR NEW.status = 'RESOLVED'
    );
  ELSE
    v_is_decision_write := (
      NEW.resolution_outcome IS DISTINCT FROM OLD.resolution_outcome
      OR NEW.decision_maker_id IS DISTINCT FROM OLD.decision_maker_id
      OR NEW.decision_timestamp IS DISTINCT FROM OLD.decision_timestamp
      OR (NEW.status = 'RESOLVED' AND OLD.status IS DISTINCT FROM 'RESOLVED')
    );
  END IF;

  IF v_is_decision_write THEN
    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
      RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may record a financial dispute decision';
    END IF;
    IF NEW.decision_maker_id IS DISTINCT FROM auth.uid() THEN
      RAISE EXCEPTION 'ACCESS_DENIED: dispute decision_maker_id must be the authenticated caller';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_dispute_cases_decision_authority ON logistics_schema.dispute_cases;
CREATE TRIGGER trg_dispute_cases_decision_authority
  BEFORE INSERT OR UPDATE ON logistics_schema.dispute_cases
  FOR EACH ROW
  EXECUTE FUNCTION logistics_schema.enforce_dispute_decision_authority();

-- ============================================================
-- SECTION 3: Authoritative financial dispute resolution RPC
-- ============================================================
-- This is the ONLY API path that may move a DISPUTE_HOLD escrow to a release state.
-- It enforces identity, financial-role authority, state and version at the database
-- boundary, records the decision on linked cases and returns an explicit
-- funds_moved=false / external_execution marker so the endpoint never reports settled
-- funds: only the authorised bank/payment provider moves money (No Custody invariant).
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
    v_target_state VARCHAR(30);
    v_new_version INTEGER;
    v_cases_updated INTEGER := 0;
    v_case RECORD;
BEGIN
    -- Step 1: authenticate
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    -- Step 2: financial-role authority. MODERATOR is excluded by construction.
    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may resolve a dispute to a financial outcome';
    END IF;

    -- Step 3: validate outcome vocabulary
    IF p_outcome NOT IN ('RELEASE_TO_TRANSPORTER', 'REFUND_TO_SHIPPER', 'SPLIT_SETTLEMENT') THEN
        RAISE EXCEPTION 'INVALID_OUTCOME: % is not a valid dispute resolution outcome', p_outcome;
    END IF;

    -- Step 4: lock the escrow and require the disputed state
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

    v_target_state := CASE p_outcome
        WHEN 'RELEASE_TO_TRANSPORTER' THEN 'RELEASED'
        WHEN 'REFUND_TO_SHIPPER' THEN 'PARTIAL_RELEASE'
        ELSE 'PARTIAL_RELEASE'
    END;

    IF v_target_state NOT IN ('RELEASED', 'PARTIAL_RELEASE') THEN
        RAISE EXCEPTION 'INVALID_TARGET_STATE: % is not a permitted dispute resolution state', v_target_state;
    END IF;

    -- Step 5: advance escrow with optimistic version lock (matches advance_escrow_state)
    v_new_version := COALESCE(v_escrow.version, 1) + 1;
    UPDATE financial_schema.escrow_records
    SET state = v_target_state,
        version = v_new_version,
        updated_by = v_caller,
        updated_at = now(),
        correlation_id = COALESCE(p_correlation_id, correlation_id)
    WHERE id = p_escrow_id
      AND version IS NOT DISTINCT FROM v_escrow.version
      AND is_deleted = FALSE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'VERSION_CONFLICT: escrow version mismatch, retry required';
    END IF;

    -- Step 6: record the authorised decision on every linked, live case. The
    -- trg_dispute_cases_decision_authority trigger re-checks the financial role and
    -- requires decision_maker_id = auth.uid().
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

    -- Step 7: internal decision + state only. No ledger, custody or external execution.
    RETURN jsonb_build_object(
        'success', true,
        'action', 'dispute_financial_outcome_recorded',
        'escrow_id', v_escrow.id::text,
        'escrow_state_from', 'DISPUTE_HOLD',
        'escrow_state_to', v_target_state,
        'new_version', v_new_version,
        'resolution_outcome', p_outcome,
        'decision_maker_id', v_caller::text,
        'dispute_cases_updated', v_cases_updated,
        'funds_moved', false,
        'external_execution', 'AUTHORISED_PAYMENT_PROVIDER_ONLY'
    );
END;
$function$;

-- Caller-session only. service_role is excluded so no backend shortcut can substitute
-- for a genuine ADMIN/SUPER_ADMIN decision; anon cannot reach it at all.
REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) TO authenticated;

COMMENT ON FUNCTION public.resolve_dispute_financial_outcome(UUID, VARCHAR, TEXT, UUID) IS
  'Resolves a DISPUTE_HOLD escrow to RELEASED/PARTIAL_RELEASE. ADMIN/SUPER_ADMIN only; MODERATOR denied at the database boundary. Records the decision on linked dispute cases. Does not move funds.';

-- ============================================================
-- SECTION 3b: Authoritative dispute-hold RPC
-- ============================================================
-- Replaces the service-role direct UPDATE in POST /api/disputes/[id]/hold. A hold is a
-- protective freeze, not a release, but it is still a financial state change: a party
-- must only be able to freeze an escrow it participates in, and MODERATOR must not be
-- able to move escrow at all. Both are checked here, not only at the route.
CREATE OR REPLACE FUNCTION public.raise_dispute_hold(
    p_escrow_id UUID,
    p_reason TEXT,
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
    v_booking logistics_schema.bookings%ROWTYPE;
    v_new_version INTEGER;
    v_is_participant BOOLEAN := FALSE;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    IF p_reason IS NULL OR length(btrim(p_reason)) < 3 THEN
        RAISE EXCEPTION 'INVALID_REASON: dispute reason must be at least 3 characters';
    END IF;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');
    IF v_role NOT IN ('SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorised to raise a dispute hold';
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    -- Uniform refusal: do not distinguish absent escrow from unauthorised escrow for participants.
    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ACCESS_DENIED: escrow not available to this caller';
    END IF;

    IF v_role IN ('SHIPPER', 'TRANSPORTER') THEN
        IF v_escrow.contract_id IS NULL THEN
            RAISE EXCEPTION 'ACCESS_DENIED: escrow not available to this caller';
        END IF;

        SELECT b.* INTO v_booking
        FROM logistics_schema.contracts c
        JOIN logistics_schema.bookings b ON b.id = c.booking_id
        WHERE c.id = v_escrow.contract_id AND c.is_deleted = FALSE AND b.is_deleted = FALSE;

        IF v_booking.id IS NULL THEN
            RAISE EXCEPTION 'ACCESS_DENIED: escrow not available to this caller';
        END IF;

        v_is_participant := (v_booking.shipper_id = v_caller OR v_booking.transporter_id = v_caller);
        IF NOT v_is_participant THEN
            RAISE EXCEPTION 'ACCESS_DENIED: escrow not available to this caller';
        END IF;
    END IF;

    IF v_escrow.state <> 'FUNDS_LOCKED' THEN
        RAISE EXCEPTION 'INVALID_TRANSITION: cannot raise a dispute hold from state %', v_escrow.state;
    END IF;

    v_new_version := COALESCE(v_escrow.version, 1) + 1;
    UPDATE financial_schema.escrow_records
    SET state = 'DISPUTE_HOLD',
        version = v_new_version,
        updated_by = v_caller,
        updated_at = now(),
        correlation_id = COALESCE(p_correlation_id, correlation_id)
    WHERE id = p_escrow_id
      AND version IS NOT DISTINCT FROM v_escrow.version
      AND is_deleted = FALSE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'VERSION_CONFLICT: escrow version mismatch, retry required';
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'dispute_hold_raised',
        'escrow_id', v_escrow.id::text,
        'escrow_state_from', 'FUNDS_LOCKED',
        'escrow_state_to', 'DISPUTE_HOLD',
        'new_version', v_new_version,
        'reason', btrim(p_reason),
        'funds_moved', false
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.raise_dispute_hold(UUID, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.raise_dispute_hold(UUID, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.raise_dispute_hold(UUID, TEXT, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.raise_dispute_hold(UUID, TEXT, UUID) TO authenticated;

COMMENT ON FUNCTION public.raise_dispute_hold(UUID, TEXT, UUID) IS
  'Freezes a FUNDS_LOCKED escrow into DISPUTE_HOLD. Participants may hold only their own escrow; ADMIN/SUPER_ADMIN may hold any; MODERATOR is denied at the database boundary.';

-- ============================================================
-- SECTION 4: Postconditions
-- ============================================================
DO $i731_post$
DECLARE
  v_def TEXT;
BEGIN
  -- New RPC shape and security posture
  SELECT pg_get_functiondef(p.oid) INTO v_def
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'resolve_dispute_financial_outcome';

  IF v_def IS NULL THEN
    RAISE EXCEPTION '086 POST: resolve_dispute_financial_outcome is absent';
  END IF;
  IF position('v_role NOT IN (''ADMIN'', ''SUPER_ADMIN'')' IN v_def) = 0 THEN
    RAISE EXCEPTION '086 POST: financial role gate missing from dispute resolution RPC';
  END IF;
  IF position('DISPUTE_HOLD' IN v_def) = 0 OR position('ACCESS_DENIED' IN v_def) = 0 THEN
    RAISE EXCEPTION '086 POST: dispute resolution state/authority gates missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'resolve_dispute_financial_outcome'
      AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
  ) THEN
    RAISE EXCEPTION '086 POST: dispute resolution RPC is not SECDEF with a pinned search_path';
  END IF;
  IF has_function_privilege('anon', 'public.resolve_dispute_financial_outcome(uuid,varchar,text,uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.resolve_dispute_financial_outcome(uuid,varchar,text,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.resolve_dispute_financial_outcome(uuid,varchar,text,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '086 POST: dispute resolution RPC EXECUTE grants are not the intended set';
  END IF;

  -- Decision guard exists and is enabled
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'logistics_schema' AND c.relname = 'dispute_cases'
      AND t.tgname = 'trg_dispute_cases_decision_authority' AND t.tgenabled <> 'D'
  ) THEN
    RAISE EXCEPTION '086 POST: dispute decision-authority trigger is missing or disabled';
  END IF;

  -- RLS still enabled and grants are least-privilege
  IF NOT EXISTS (
    SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'logistics_schema' AND c.relname = 'dispute_cases' AND c.relrowsecurity
  ) THEN
    RAISE EXCEPTION '086 POST: RLS is no longer enabled on dispute_cases';
  END IF;
  IF NOT has_table_privilege('authenticated', 'logistics_schema.dispute_cases', 'SELECT')
     OR NOT has_table_privilege('authenticated', 'logistics_schema.dispute_cases', 'INSERT')
     OR NOT has_table_privilege('authenticated', 'logistics_schema.dispute_cases', 'UPDATE')
     OR has_table_privilege('authenticated', 'logistics_schema.dispute_cases', 'DELETE') THEN
    RAISE EXCEPTION '086 POST: dispute_cases authenticated grants are not the intended set';
  END IF;

  -- Protected I-7.1 confirmation authority unchanged
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'confirm_payment_via_webhook'
      AND p.prosecdef
  ) THEN
    RAISE EXCEPTION '086 POST: confirm_payment_via_webhook is absent or no longer SECDEF';
  END IF;
  IF has_function_privilege('anon', 'public.confirm_payment_via_webhook(uuid,varchar,varchar,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.confirm_payment_via_webhook(uuid,varchar,varchar,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.confirm_payment_via_webhook(uuid,varchar,varchar,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '086 POST: confirm_payment_via_webhook grants changed';
  END IF;

  -- Protected I-6 functions still present and SECDEF
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname IN ('execute_settlement', 'advance_escrow_state')
      AND p.prosecdef
    GROUP BY p.prosecdef HAVING count(*) = 2
  ) THEN
    RAISE EXCEPTION '086 POST: an I-6 escrow/settlement function is absent or no longer SECDEF';
  END IF;

  -- Hold RPC shape and grants
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'raise_dispute_hold'
      AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
  ) THEN
    RAISE EXCEPTION '086 POST: raise_dispute_hold is absent, not SECDEF or missing pinned search_path';
  END IF;
  IF has_function_privilege('anon', 'public.raise_dispute_hold(uuid,text,uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.raise_dispute_hold(uuid,text,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.raise_dispute_hold(uuid,text,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '086 POST: raise_dispute_hold EXECUTE grants are not the intended set';
  END IF;
END
$i731_post$;

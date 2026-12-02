-- NexCargo Migration 087 - I-7.3.2 Financial state-transition authority hardening
--
-- Problem corrected (evidence gathered against the live development schema and the
-- complete call graph of public.advance_escrow_state):
--
--   1. public.advance_escrow_state(uuid, varchar, uuid) was directly executable by
--      `authenticated`. Its only actor check was `auth.uid() IS NOT NULL`, and the
--      full JSON ACL was {postgres=X/postgres,authenticated=X/postgres}. Any signed-in
--      user - including a MODERATOR - could therefore move a financial escrow across
--      any legal transition by calling the RPC directly, without an API, without a
--      settlement request, without a completed contract and without an audit decision.
--
--   2. Every legitimate live caller is another SECURITY DEFINER function owned by
--      postgres: public.initiate_payment_intent(...) (PENDING_CREATION ->
--      FUNDS_INITIATED) and public.execute_settlement(...) (FUNDS_LOCKED ->
--      RELEASE_ELIGIBLE -> RELEASED/PARTIAL_RELEASE). public.confirm_payment_via_webhook
--      owns its own UPDATE path and does not call this function. No TypeScript caller
--      exists: EscrowService.advanceState() is exported but unused in the application.
--
--   3. Therefore the direct authenticated execution grant is the vulnerability. The
--      function must become an internal primitive reachable only through the governed,
--      separately authorised SECURITY DEFINER workflows - not a general-purpose RPC.
--
-- Governing authority:
--   PROMPT 0 v1.3 §PERMISSION RULES: Moderators -> investigation only, no financial
--     edits; Admin = system configuration + governed escrow intervention through the
--     Escrow Intervention Request process; the bank or authorised payment provider is
--     the sole external financial execution authority.
--   MOD-005 §4.3/§7.4: settlement approval is internal and is not execution; no release
--     occurs without bank confirmation; NexCargo sends instructions, the bank executes.
--   MOD-005 §4.4: only Admin or SUPER_ADMIN may resolve a dispute to a financial outcome.
--   ESS-001F §15.1-§15.5 (as cited by PROMPT 0 v1.3) for the financial authority model.
--
-- Security design:
--   * SECURITY DEFINER, pinned search_path, owner postgres preserved.
--   * Explicit transition-authority matrix inside the function (defence in depth):
--       - MODERATOR / DISPATCHER: denied for every transition.
--       - ADMIN / SUPER_ADMIN: all legal transitions.
--       - Participant (booking shipper/transporter) or escrow creator: participant
--         transitions only; cannot move an escrow out of DISPUTE_HOLD, cannot mark a
--         payment FUNDS_CONFIRMED/FUNDS_LOCKED (provider webhook only), cannot close.
--       - Everyone else: denied.
--   * EXECUTE revoked from PUBLIC, anon, authenticated and service_role. The function
--     remains executable by its postgres owner, so the legitimate nested calls inside
--     public.initiate_payment_intent and public.execute_settlement continue to work.
--   * Original state machine, idempotency, FOR UPDATE row lock and optimistic version
--     check are preserved byte-for-byte in behaviour.
--
-- Not changed by this migration: execute_settlement, approve_settlement,
-- create_settlement_request, confirm_payment_via_webhook, initiate_payment_intent,
-- accept_and_finalize_contract, complete_contract, get_escrow_with_details,
-- update_platform_fee_config, resolve_dispute_financial_outcome, raise_dispute_hold.
-- Their definition and ACL hashes are asserted below.

-- ============================================================
-- SECTION 1: Preconditions
-- ============================================================
DO $i732_pre$
BEGIN
  IF to_regprocedure('public.advance_escrow_state(uuid,character varying,uuid)') IS NULL THEN
    RAISE EXCEPTION '087 PRE: public.advance_escrow_state(uuid,varchar,uuid) is absent';
  END IF;
  IF to_regclass('financial_schema.escrow_records') IS NULL THEN
    RAISE EXCEPTION '087 PRE: financial_schema.escrow_records is absent';
  END IF;
  IF to_regclass('logistics_schema.contracts') IS NULL
     OR to_regclass('logistics_schema.bookings') IS NULL THEN
    RAISE EXCEPTION '087 PRE: contract/booking ownership tables are absent';
  END IF;
  IF to_regprocedure('public.effective_user_role()') IS NULL
     OR to_regprocedure('public.effective_marketplace_role()') IS NULL THEN
    RAISE EXCEPTION '087 PRE: role-resolution functions are absent';
  END IF;
  IF to_regprocedure('public.execute_settlement(uuid,uuid)') IS NULL
     OR to_regprocedure('public.initiate_payment_intent(uuid,character varying,uuid)') IS NULL
     OR to_regprocedure('public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)') IS NULL THEN
    RAISE EXCEPTION '087 PRE: a protected I-6/I-7 function is absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'financial_schema' AND c.relname = 'escrow_records'
      AND t.tgname = 'trg_escrow_records_financial_audit' AND t.tgenabled <> 'D'
  ) THEN
    RAISE EXCEPTION '087 PRE: escrow financial audit trigger is missing or disabled';
  END IF;
END
$i732_pre$;

-- ============================================================
-- SECTION 2: Hardened internal transition primitive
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

    -- --------------------------------------------------------
    -- I-7.3.2 actor authority (defence in depth; the EXECUTE grant is the
    -- primary boundary and is removed in Section 3)
    -- --------------------------------------------------------
    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');

    -- Platform governance role separation: a Moderator investigates and recommends but
    -- never exercises financial authority. A Dispatcher is operational delegation only.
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

    -- Financial decision points reserved to governance / the trusted provider ingress.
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

    -- Idempotency guard AFTER authority, so an unauthorised replay is never a success.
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

COMMENT ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) IS
  'Internal escrow transition primitive. Executable only by its postgres owner; reached through the governed SECURITY DEFINER workflows initiate_payment_intent and execute_settlement. Body denies MODERATOR/DISPATCHER, restricts participants to non-decision transitions and reserves DISPUTE_HOLD release, payment confirmation and closure to ADMIN/SUPER_ADMIN or the provider ingress.';

-- ============================================================
-- SECTION 3: Least-privilege execution boundary
-- ============================================================
-- This is the correction, not a broad revocation: the call graph shows no legitimate
-- external caller. Nested SECURITY DEFINER calls run as the postgres owner and still
-- execute the function, so initiate_payment_intent and execute_settlement are unaffected.
REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM authenticated;
REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM service_role;

-- ============================================================
-- SECTION 4: Postconditions
-- ============================================================
DO $i732_post$
DECLARE
    v_def TEXT;
    v_hash TEXT;
    v_expected RECORD;
BEGIN
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'advance_escrow_state';

    IF v_def IS NULL THEN
        RAISE EXCEPTION '087 POST: advance_escrow_state is absent';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = 'advance_escrow_state'
          AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
    ) THEN
        RAISE EXCEPTION '087 POST: advance_escrow_state is not SECDEF with a pinned search_path';
    END IF;
    IF position('v_role IN (''MODERATOR'', ''DISPATCHER'')' IN v_def) = 0 THEN
        RAISE EXCEPTION '087 POST: governance-role denial missing from advance_escrow_state';
    END IF;
    IF position('only ADMIN or SUPER_ADMIN may move an escrow out of DISPUTE_HOLD' IN v_def) = 0 THEN
        RAISE EXCEPTION '087 POST: DISPUTE_HOLD release authority missing';
    END IF;
    IF position('payment confirmation is reserved to the trusted provider webhook' IN v_def) = 0 THEN
        RAISE EXCEPTION '087 POST: payment-confirmation authority missing';
    END IF;
    IF position('VERSION_CONFLICT' IN v_def) = 0 OR position('FOR UPDATE' IN v_def) = 0 THEN
        RAISE EXCEPTION '087 POST: concurrency/version protection missing';
    END IF;

    IF has_function_privilege('anon', 'public.advance_escrow_state(uuid,varchar,uuid)', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.advance_escrow_state(uuid,varchar,uuid)', 'EXECUTE')
       OR has_function_privilege('service_role', 'public.advance_escrow_state(uuid,varchar,uuid)', 'EXECUTE') THEN
        RAISE EXCEPTION '087 POST: advance_escrow_state is still directly executable by an API role';
    END IF;
    IF NOT has_function_privilege('postgres', 'public.advance_escrow_state(uuid,varchar,uuid)', 'EXECUTE') THEN
        RAISE EXCEPTION '087 POST: owner lost EXECUTE on advance_escrow_state';
    END IF;

    -- Protected I-6/I-7 definitions and ACLs must be byte-identical to the pre-087 baseline.
    FOR v_expected IN
        SELECT * FROM (VALUES
            ('execute_settlement', 'c07a74dc4d2beef2049254d12f534629', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('approve_settlement', '762a6360e91aed28e439b78664ae74ea', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('create_settlement_request', 'a0746af37b7f208d1776f6457191961f', '791d2b1e22edbb03f97770724fbb588b'),
            ('confirm_payment_via_webhook', 'a0c707f6a7dadb96bf675837bf5025fe', 'db23e67d6fad77fdfa003856d807d6af'),
            ('initiate_payment_intent', 'a46b817f5b77e6afa99e64ad31a086f5', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('accept_and_finalize_contract', 'c32f0e9dda8457837c9a515a024eaffe', 'd1707186c8e5f1577bde2338d7541aec'),
            ('complete_contract', '587acdd250a4b7cc347fedd91321f736', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('get_escrow_with_details', 'a3612afc7e9858f365a7db3ac51b9c6c', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('update_platform_fee_config', 'b07ddb8422d658227283c8421f86ad1a', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('resolve_dispute_financial_outcome', 'eba6add32ebedd7ba03be013ca884b16', '5fc13192159b7c60c3a808895ae2c2c8'),
            ('raise_dispute_hold', '30ada0881601c8b9cad81be14966386d', '5fc13192159b7c60c3a808895ae2c2c8')
        ) AS t(fn_name, def_hash, acl_hash)
    LOOP
        SELECT md5(pg_get_functiondef(p.oid)) INTO v_hash
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = v_expected.fn_name;
        IF v_hash IS DISTINCT FROM v_expected.def_hash THEN
            RAISE EXCEPTION '087 POST: protected function % definition changed', v_expected.fn_name;
        END IF;
        SELECT md5(COALESCE(p.proacl::text, '')) INTO v_hash
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = v_expected.fn_name;
        IF v_hash IS DISTINCT FROM v_expected.acl_hash THEN
            RAISE EXCEPTION '087 POST: protected function % ACL changed', v_expected.fn_name;
        END IF;
    END LOOP;

    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'financial_schema' AND c.relname = 'escrow_records'
          AND t.tgname = 'trg_escrow_records_financial_audit' AND t.tgenabled <> 'D'
    ) THEN
        RAISE EXCEPTION '087 POST: escrow financial audit trigger missing or disabled';
    END IF;
END
$i732_post$;

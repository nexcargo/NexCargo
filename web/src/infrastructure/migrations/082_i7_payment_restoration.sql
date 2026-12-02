-- ============================================================================
-- NexCargo Migration 082 — I-7.1 Payment Database Restoration
--
-- Authority: LA-authorized implementation for I-7.1 (payment DB restoration).
-- Trusted baseline: b4a0919d2088221ee52b8493c4a116472019b374
-- Target: development Supabase project only (cvdggspiudmudbbdkjrc).
--
-- PURPOSE
--   Restore the four payment/ledger helper functions that exist only in the
--   unapplied 030_c4_financial_execution.sql:
--     * public.initiate_payment_intent(uuid, varchar, uuid)
--     * public.confirm_payment_via_webhook(uuid, varchar, varchar, uuid)
--     * public.get_escrow_with_details(uuid)
--     * public.update_platform_fee_config(numeric, uuid)
--
--   Migration 030 was never recorded in supabase_migrations.schema_migrations,
--   so all four are absent from the development database (measured before this
--   migration). The application calls initiate_payment_intent from
--   PaymentInitiationService and confirm_payment_via_webhook from the unified
--   payment webhook, so the funding path is non-functional without them.
--
-- NON-GOALS / NON-NEGOTIABLE I-6 PROTECTION
--   This migration deliberately does NOT redefine, replace or weaken:
--     * public.execute_settlement(uuid, uuid)
--     * public.approve_settlement(uuid, uuid)
--     * public.create_settlement_request(uuid, varchar, varchar, numeric, uuid)
--   Migration 030 must never be replayed wholesale: its execute_settlement
--   predates 076/078 and would drop the D-I6-02 contract-completion gate, the
--   MODERATOR exclusion and the RELEASE_ELIGIBLE transition. The three I-6
--   functions are asserted at the end of this file to retain those properties.
--
--   No provider integration, no schema/table/policy change, no seed data, no
--   RLS change and no audit-trigger change is introduced here.
--
-- ADAPTATIONS FROM 030 (required to match the live schema)
--   1. Role checks use public.effective_user_role() / effective_marketplace_role()
--      instead of auth.jwt()->>'role'. The JWT role claim is transport-level and
--      crossing the no-custody boundary with it would grant SUPER_ADMIN without
--      a validated platform role (the defect corrected by migration 080).
--   2. platform_fee_config has a UNIQUE(key) constraint in the live schema, so a
--      new configuration row cannot be inserted per change. The fee update is an
--      in-place versioned UPDATE; the audit trigger records the change.
--   3. confirm_payment_via_webhook is service_role only. The trusted server-side
--      webhook route verifies HMAC before calling it. Authenticated shippers and
--      anonymous/public callers cannot self-confirm a payment.
--   4. Escrow transitions inside confirmation are written inline with the same
--      legal transition chain (PENDING_CREATION -> FUNDS_INITIATED ->
--      FUNDS_CONFIRMED -> FUNDS_LOCKED). advance_escrow_state() requires a user
--      JWT and therefore cannot be used from the service_role webhook path.
--   5. Failed callbacks do not force an illegal reverse escrow transition. The
--      escrow remains FUNDS_INITIATED so a retry can create a new intent.
--
-- ROLLBACK (forward-only file; run only with LA authorization):
--   DROP FUNCTION IF EXISTS public.update_platform_fee_config(numeric, uuid);
--   DROP FUNCTION IF EXISTS public.get_escrow_with_details(uuid);
--   DROP FUNCTION IF EXISTS public.confirm_payment_via_webhook(uuid, varchar, varchar, uuid);
--   DROP FUNCTION IF EXISTS public.initiate_payment_intent(uuid, varchar, uuid);
--   DELETE FROM supabase_migrations.schema_migrations WHERE name = '082_i7_payment_restoration';
-- ============================================================================

-- ============================================================================
-- SECTION 0: Pre-state assertions (fail loudly on missing dependencies)
-- ============================================================================
DO $i7_pre$
BEGIN
  IF to_regclass('financial_schema.payment_intents') IS NULL
     OR to_regclass('financial_schema.escrow_records') IS NULL
     OR to_regclass('financial_schema.financial_ledger_entries') IS NULL
     OR to_regclass('financial_schema.platform_fee_config') IS NULL THEN
    RAISE EXCEPTION '082 PRE: a required financial_schema table is absent';
  END IF;
  IF to_regclass('logistics_schema.contracts') IS NULL
     OR to_regclass('logistics_schema.bookings') IS NULL THEN
    RAISE EXCEPTION '082 PRE: a required logistics_schema table is absent';
  END IF;
  IF to_regprocedure('public.advance_escrow_state(uuid,character varying,uuid)') IS NULL THEN
    RAISE EXCEPTION '082 PRE: public.advance_escrow_state(uuid,varchar,uuid) is absent';
  END IF;
  IF to_regprocedure('public.effective_user_role()') IS NULL
     OR to_regprocedure('public.effective_marketplace_role()') IS NULL THEN
    RAISE EXCEPTION '082 PRE: a platform role resolver is absent';
  END IF;
  IF to_regprocedure('public.execute_settlement(uuid,uuid)') IS NULL
     OR to_regprocedure('public.approve_settlement(uuid,uuid)') IS NULL
     OR to_regprocedure('public.create_settlement_request(uuid,character varying,character varying,numeric,uuid)') IS NULL THEN
    RAISE EXCEPTION '082 PRE: an I-6 settlement function is absent (076/078/080 not applied)';
  END IF;
END
$i7_pre$;

-- ============================================================================
-- SECTION 1: SECDEF FUNCTION — initiate_payment_intent()
-- ============================================================================
-- Creates a payment intent tied to an escrow record. Amount and currency are
-- derived from the escrow row (authoritative) and never from client input.
-- Ownership: the booking shipper, the escrow creator, or ADMIN/SUPER_ADMIN.
-- MODERATOR is deliberately excluded from financial initiation.
-- Idempotent: an active INITIATED/PENDING intent is returned instead of a new
-- one; concurrent calls serialise on the escrow row lock.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.initiate_payment_intent(
    p_escrow_id UUID,
    p_payment_method VARCHAR,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_existing financial_schema.payment_intents%ROWTYPE;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_caller UUID;
    v_role TEXT;
    v_intent_id UUID;
    v_idempotency_key TEXT;
    v_authorized BOOLEAN := FALSE;
    v_state VARCHAR;
BEGIN
    -- Step 1: Authenticate the actor (no anonymous execution)
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    -- Step 2: Lock the escrow record; this is the idempotency serialisation point
    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found', p_escrow_id;
    END IF;

    -- Step 3: Resolve the owning parties from escrow -> contract -> booking
    IF v_escrow.contract_id IS NOT NULL THEN
        SELECT * INTO v_contract
        FROM logistics_schema.contracts
        WHERE id = v_escrow.contract_id AND is_deleted = FALSE;

        IF v_contract.id IS NOT NULL THEN
            SELECT * INTO v_booking
            FROM logistics_schema.bookings
            WHERE id = v_contract.booking_id AND is_deleted = FALSE;
        END IF;
    END IF;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');
    v_authorized := COALESCE(
          v_caller = v_escrow.created_by
       OR (v_booking.id IS NOT NULL AND v_caller = v_booking.shipper_id)
       OR v_role IN ('ADMIN', 'SUPER_ADMIN'),
       FALSE);

    IF NOT v_authorized THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorized to initiate payment for escrow %', p_escrow_id;
    END IF;

    -- Step 4: Escrow must be fundable
    IF v_escrow.state IS NULL
       OR v_escrow.state NOT IN ('PENDING_CREATION', 'FUNDS_INITIATED') THEN
        RAISE EXCEPTION 'ESCROW_NOT_READY: escrow is in state %, cannot initiate new payment', v_escrow.state;
    END IF;

    -- Step 5: Validate the authoritative escrow amount/currency
    IF v_escrow.amount IS NULL OR v_escrow.amount <= 0 THEN
        RAISE EXCEPTION 'INVALID_ESCROW_AMOUNT: escrow amount must be positive';
    END IF;
    IF v_escrow.currency IS NULL OR v_escrow.currency NOT IN ('MZN', 'USD', 'ZAR') THEN
        RAISE EXCEPTION 'INVALID_ESCROW_CURRENCY: unsupported escrow currency %', v_escrow.currency;
    END IF;

    -- Step 6: Validate the payment method against the persisted enum
    IF p_payment_method IS NULL
       OR p_payment_method NOT IN ('MPESA', 'MKESH', 'EMOLA', 'CARD', 'PAYPAL', 'BANK_TRANSFER') THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: % is not supported', p_payment_method;
    END IF;

    -- Step 7: Idempotency — return an active intent instead of duplicating
    SELECT * INTO v_existing
    FROM financial_schema.payment_intents
    WHERE escrow_id = p_escrow_id
      AND status IN ('INITIATED', 'PENDING')
      AND is_deleted = FALSE
    LIMIT 1;

    IF v_existing.id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'existing_payment_intent',
            'payment_intent_id', v_existing.id::text,
            'status', v_existing.status,
            'amount', v_existing.amount,
            'currency', v_existing.currency,
            'payment_method', v_existing.payment_method,
            'message', 'Active payment intent already exists for this escrow.'
        );
    END IF;

    -- Step 8: Create the intent with authoritative amount/currency
    v_idempotency_key := 'IDEMP-' || p_escrow_id::text || '-' || p_payment_method
        || '-' || replace(now()::text, ':', '-');

    INSERT INTO financial_schema.payment_intents (
        escrow_id, amount, currency, payment_method, status,
        idempotency_key, created_by, correlation_id
    ) VALUES (
        p_escrow_id,
        v_escrow.amount,
        v_escrow.currency,
        p_payment_method,
        'INITIATED',
        v_idempotency_key,
        v_caller,
        p_correlation_id
    ) RETURNING id INTO v_intent_id;

    -- Step 9: Advance the escrow through the authoritative state machine
    PERFORM public.advance_escrow_state(p_escrow_id, 'FUNDS_INITIATED', p_correlation_id);

    -- Step 10: Post-state assertions
    IF NOT EXISTS (
        SELECT 1 FROM financial_schema.payment_intents
        WHERE id = v_intent_id AND status = 'INITIATED' AND is_deleted = FALSE
    ) THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: payment intent % was not persisted as INITIATED', v_intent_id;
    END IF;

    SELECT state INTO v_state
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE;

    IF v_state IS DISTINCT FROM 'FUNDS_INITIATED' THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: escrow % is in %, expected FUNDS_INITIATED', p_escrow_id, v_state;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'payment_intent_created',
        'payment_intent_id', v_intent_id::text,
        'escrow_id', p_escrow_id::text,
        'amount', v_escrow.amount,
        'currency', v_escrow.currency,
        'payment_method', p_payment_method,
        'status', 'INITIATED',
        'idempotency_key', v_idempotency_key,
        'message', 'Payment intent created. Escrow advanced to FUNDS_INITIATED.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.initiate_payment_intent(UUID, VARCHAR, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.initiate_payment_intent(UUID, VARCHAR, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.initiate_payment_intent(UUID, VARCHAR, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.initiate_payment_intent(UUID, VARCHAR, UUID) TO authenticated;

COMMENT ON FUNCTION public.initiate_payment_intent(UUID, VARCHAR, UUID) IS
  'I-7.1: creates a payment intent for an escrow using authoritative escrow amount/currency.
   Caller must be the booking shipper, escrow creator, ADMIN or SUPER_ADMIN; MODERATOR is excluded.
   Idempotent on active intent; serialises on the escrow row lock.';

-- ============================================================================
-- SECTION 2: SECDEF FUNCTION — confirm_payment_via_webhook()
-- ============================================================================
-- Processes a verified provider callback atomically: payment intent status,
-- escrow lock transitions, and the double-entry ledger pair commit together.
-- Duplicate callbacks return idempotently with no additional financial effect.
-- Trusted ingress: service_role only (server-side webhook, HMAC verified upstream).
-- Authenticated users and anonymous/public execution are denied.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.confirm_payment_via_webhook(
    p_payment_intent_id UUID,
    p_provider_reference VARCHAR,
    p_callback_status VARCHAR,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_intent financial_schema.payment_intents%ROWTYPE;
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_caller UUID;
    v_is_service BOOLEAN;
    v_status VARCHAR;
    v_state VARCHAR;
    v_new_version INTEGER;
    v_txn_ref TEXT;
    v_ledger_entry_count INTEGER := 0;
    v_provider_ref VARCHAR;
BEGIN
    -- Step 1: Confirmation is reserved for the trusted server-side webhook
    -- ingress. A shipper must never be able to mark their own payment CONFIRMED
    -- and fabricate an escrow lock / ledger pair without funds moving.
    v_caller := auth.uid();
    v_is_service := (COALESCE(auth.role(), '') = 'service_role');

    IF NOT v_is_service THEN
        RAISE EXCEPTION 'UNAUTHORIZED: payment confirmation requires the trusted service_role webhook ingress';
    END IF;

    v_status := UPPER(COALESCE(p_callback_status, ''));

    -- Step 2: Lock the payment intent (duplicate-callback serialisation point)
    SELECT * INTO v_intent
    FROM financial_schema.payment_intents
    WHERE id = p_payment_intent_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_intent.id IS NULL THEN
        RAISE EXCEPTION 'PAYMENT_INTENT_NOT_FOUND: payment intent % not found', p_payment_intent_id;
    END IF;

    -- Idempotency: an already-confirmed intent is a successful replay.
    IF v_intent.status = 'CONFIRMED' THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'payment_already_confirmed',
            'payment_intent_id', v_intent.id::text,
            'status', 'CONFIRMED',
            'message', 'Payment already confirmed. Idempotent replay ignored.'
        );
    END IF;

    IF v_intent.status = 'REFUNDED' THEN
        RAISE EXCEPTION 'PAYMENT_ALREADY_REFUNDED: intent % has been refunded', p_payment_intent_id;
    END IF;

    -- Step 3: Lock the escrow row
    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = v_intent.escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % for payment intent % not found',
            v_intent.escrow_id, p_payment_intent_id;
    END IF;

    -- Step 4: Failure callbacks. Do NOT force an illegal reverse escrow
    -- transition; FUNDS_INITIATED remains retryable.
    IF v_status IN ('FAILED', 'CANCELLED', 'REJECTED') THEN
        IF v_intent.status = 'FAILED' THEN
            RETURN jsonb_build_object(
                'success', true,
                'action', 'payment_already_failed',
                'payment_intent_id', v_intent.id::text,
                'status', 'FAILED',
                'message', 'Payment already failed. Idempotent replay ignored.'
            );
        END IF;

        v_new_version := COALESCE(v_intent.version, 1) + 1;
        UPDATE financial_schema.payment_intents
        SET status = 'FAILED',
            failure_reason = COALESCE(NULLIF(v_status, ''), 'Provider reported failure'),
            updated_at = now(),
            version = v_new_version,
            updated_by = v_caller
        WHERE id = p_payment_intent_id AND is_deleted = FALSE;

        RETURN jsonb_build_object(
            'success', true,
            'action', 'payment_failed',
            'payment_intent_id', v_intent.id::text,
            'status', 'FAILED',
            'provider_reference', p_provider_reference,
            'message', 'Payment failed per provider callback.'
        );
    END IF;

    -- Step 6: Only success statuses may confirm
    IF v_status NOT IN ('COMPLETED', 'CONFIRMED', 'SUCCESS') THEN
        RAISE EXCEPTION 'INVALID_CALLBACK_STATUS: % is not a valid payment callback status', p_callback_status;
    END IF;

    v_provider_ref := btrim(COALESCE(p_provider_reference, ''));
    IF v_provider_ref = '' THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_REFERENCE: a provider reference is required to confirm a payment';
    END IF;
    IF length(v_provider_ref) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_REFERENCE: provider reference exceeds 255 characters';
    END IF;

    -- H1: an escrow can only be funded once. Reject a late success for a second
    -- intent after another confirmation already locked the escrow.
    IF v_escrow.state IS NULL
       OR v_escrow.state NOT IN ('PENDING_CREATION', 'FUNDS_INITIATED', 'FUNDS_CONFIRMED') THEN
        RAISE EXCEPTION 'ESCROW_ALREADY_FUNDED: escrow % is in state %, cannot confirm another payment',
            v_escrow.id, v_escrow.state;
    END IF;

    -- Ledger amounts/currency must match the authoritative escrow row.
    IF v_intent.amount IS DISTINCT FROM v_escrow.amount
       OR v_intent.currency IS DISTINCT FROM v_escrow.currency THEN
        RAISE EXCEPTION 'INTENT_ESCROW_MISMATCH: payment intent % diverges from escrow % amount/currency',
            p_payment_intent_id, v_escrow.id;
    END IF;

    -- Step 7: Confirm the intent
    v_new_version := COALESCE(v_intent.version, 1) + 1;
    UPDATE financial_schema.payment_intents
    SET status = 'CONFIRMED',
        provider_reference_id = v_provider_ref,
        external_transaction_ref = v_provider_ref,
        failure_reason = NULL,
        updated_at = now(),
        version = v_new_version,
        updated_by = v_caller
    WHERE id = p_payment_intent_id AND is_deleted = FALSE;

    -- Step 8: Advance escrow to FUNDS_LOCKED through the legal chain. The H1
    -- guard above guarantees a pre-lock state. The row is already locked, so
    -- these updates cannot race.
    v_state := v_escrow.state;

    IF v_state = 'PENDING_CREATION' THEN
        UPDATE financial_schema.escrow_records
        SET state = 'FUNDS_INITIATED',
            updated_at = now(),
            version = COALESCE(version, 1) + 1,
            updated_by = v_caller,
            correlation_id = COALESCE(p_correlation_id, correlation_id)
        WHERE id = v_escrow.id AND is_deleted = FALSE;
        v_state := 'FUNDS_INITIATED';
    END IF;

    IF v_state = 'FUNDS_INITIATED' THEN
        UPDATE financial_schema.escrow_records
        SET state = 'FUNDS_CONFIRMED',
            updated_at = now(),
            version = COALESCE(version, 1) + 1,
            updated_by = v_caller,
            correlation_id = COALESCE(p_correlation_id, correlation_id)
        WHERE id = v_escrow.id AND is_deleted = FALSE;
        v_state := 'FUNDS_CONFIRMED';
    END IF;

    IF v_state = 'FUNDS_CONFIRMED' THEN
        UPDATE financial_schema.escrow_records
        SET state = 'FUNDS_LOCKED',
            updated_at = now(),
            version = COALESCE(version, 1) + 1,
            updated_by = v_caller,
            correlation_id = COALESCE(p_correlation_id, correlation_id)
        WHERE id = v_escrow.id AND is_deleted = FALSE;
        v_state := 'FUNDS_LOCKED';
    END IF;

    -- Step 9: Record the balanced double-entry payment pair exactly once.
    -- The unique index (transaction_reference, entry_sequence) is the second
    -- line of defence; this existence check keeps replays side-effect free.
    v_txn_ref := 'TXN-PAY-' || p_payment_intent_id::text;

    IF NOT EXISTS (
        SELECT 1 FROM financial_schema.financial_ledger_entries
        WHERE transaction_reference = v_txn_ref
    ) THEN
        INSERT INTO financial_schema.financial_ledger_entries (
            transaction_reference, entry_sequence, debit_credit_type,
            amount, currency, source, destination, entry_type,
            reconciliation_status, created_by, correlation_id
        ) VALUES
        (v_txn_ref, 1, 'DEBIT', v_escrow.amount, v_escrow.currency,
         'SHIPPER_PAYMENT_' || v_intent.payment_method,
         'ESCROW_HOLD_' || v_intent.escrow_id::text,
         'PAYMENT', 'ALIGNED', v_caller, p_correlation_id),
        (v_txn_ref, 2, 'CREDIT', v_escrow.amount, v_escrow.currency,
         'ESCROW_HOLD_' || v_intent.escrow_id::text,
         'AVAILABLE_FUNDS_' || v_intent.escrow_id::text,
         'PAYMENT', 'ALIGNED', v_caller, p_correlation_id);
        v_ledger_entry_count := 2;
    ELSE
        SELECT COUNT(*) INTO v_ledger_entry_count
        FROM financial_schema.financial_ledger_entries
        WHERE transaction_reference = v_txn_ref;
    END IF;

    -- Step 10: Post-state assertions
    IF (SELECT status FROM financial_schema.payment_intents WHERE id = p_payment_intent_id) <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: payment intent % is not CONFIRMED', p_payment_intent_id;
    END IF;

    IF (SELECT state FROM financial_schema.escrow_records WHERE id = v_escrow.id) IS DISTINCT FROM 'FUNDS_LOCKED' THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: escrow % did not reach FUNDS_LOCKED', v_escrow.id;
    END IF;

    IF (SELECT COUNT(*) FROM financial_schema.financial_ledger_entries WHERE transaction_reference = v_txn_ref) <> 2 THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: payment % does not have exactly one balanced ledger pair', p_payment_intent_id;
    END IF;

    IF (SELECT COALESCE(SUM(CASE WHEN debit_credit_type = 'DEBIT' THEN amount ELSE -amount END), 0)
        FROM financial_schema.financial_ledger_entries
        WHERE transaction_reference = v_txn_ref) <> 0 THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: payment ledger pair for % is not balanced', p_payment_intent_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'payment_confirmed_and_escrow_locked',
        'payment_intent_id', v_intent.id::text,
        'escrow_id', v_intent.escrow_id::text,
        'escrow_state', v_state,
        'provider_reference', p_provider_reference,
        'amount', v_intent.amount,
        'currency', v_intent.currency,
        'ledger_entries_created', v_ledger_entry_count,
        'message', 'Payment confirmed. Escrow locked. Double-entry ledger recorded.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.confirm_payment_via_webhook(UUID, VARCHAR, VARCHAR, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.confirm_payment_via_webhook(UUID, VARCHAR, VARCHAR, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.confirm_payment_via_webhook(UUID, VARCHAR, VARCHAR, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_payment_via_webhook(UUID, VARCHAR, VARCHAR, UUID) TO service_role;

COMMENT ON FUNCTION public.confirm_payment_via_webhook(UUID, VARCHAR, VARCHAR, UUID) IS
  'I-7.1: atomically confirms a provider callback (intent status + escrow FUNDS_LOCKED + balanced ledger pair).
   Duplicate success/failure callbacks are idempotent and produce no extra financial effect.
   Service-role (trusted webhook ingress) only; authenticated users and anon cannot self-confirm payments.';

-- ============================================================================
-- SECTION 3: SECDEF FUNCTION — get_escrow_with_details()
-- ============================================================================
-- Read helper for escrow + contract + booking + payment intents + settlements.
-- Authorization is enforced inside the function: the caller must be the escrow
-- creator, the booking shipper/transporter, or ADMIN/SUPER_ADMIN/MODERATOR.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_escrow_with_details(
    p_escrow_id UUID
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
    v_authorized BOOLEAN := FALSE;
    result jsonb;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE;

    IF v_escrow.id IS NULL THEN
        RETURN jsonb_build_object('error', 'ESCROW_NOT_FOUND', 'code', 'ERR_404');
    END IF;

    IF v_escrow.contract_id IS NOT NULL THEN
        SELECT * INTO v_contract
        FROM logistics_schema.contracts
        WHERE id = v_escrow.contract_id AND is_deleted = FALSE;

        IF v_contract.id IS NOT NULL THEN
            SELECT * INTO v_booking
            FROM logistics_schema.bookings
            WHERE id = v_contract.booking_id AND is_deleted = FALSE;
        END IF;
    END IF;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');
    v_authorized := COALESCE(
          v_caller = v_escrow.created_by
       OR v_caller = v_booking.shipper_id
       OR v_caller = v_booking.transporter_id
       OR v_role IN ('ADMIN', 'SUPER_ADMIN', 'MODERATOR'),
       FALSE);

    IF NOT v_authorized THEN
        RAISE EXCEPTION 'ACCESS_DENIED: caller is not authorized to read escrow %', p_escrow_id;
    END IF;

    WITH escrow_data AS (
        SELECT
            e.id AS escrow_id,
            e.contract_id,
            e.amount,
            e.currency,
            e.state,
            e.payment_method,
            e.external_transaction_ref,
            e.bank_confirmation_status,
            e.created_by,
            e.updated_by,
            e.correlation_id,
            e.version,
            e.created_at,
            e.updated_at
        FROM financial_schema.escrow_records e
        WHERE e.id = p_escrow_id AND e.is_deleted = FALSE
    ),
    contract_data AS (
        SELECT
            c.id AS contract_id,
            c.booking_id,
            c.acceptance_status,
            c.base_amount,
            c.currency AS contract_currency
        FROM logistics_schema.contracts c
        JOIN escrow_data ed ON c.id = ed.contract_id
        WHERE c.is_deleted = FALSE
    ),
    booking_data AS (
        SELECT
            b.id AS booking_id,
            b.shipper_id,
            b.transporter_id,
            b.status AS booking_status
        FROM logistics_schema.bookings b
        JOIN contract_data cd ON b.id = cd.booking_id
        WHERE b.is_deleted = FALSE
    ),
    payment_intent_data AS (
        SELECT json_agg(
            jsonb_build_object(
                'paymentIntentId', pi.id::text,
                'amount', pi.amount,
                'currency', pi.currency,
                'status', pi.status,
                'paymentMethod', pi.payment_method,
                'providerReferenceId', pi.provider_reference_id,
                'createdAt', pi.created_at
            )
        )::jsonb AS intents
        FROM financial_schema.payment_intents pi
        JOIN escrow_data ed ON pi.escrow_id = ed.escrow_id
        WHERE pi.is_deleted = FALSE
    ),
    settlement_req_data AS (
        SELECT json_agg(
            jsonb_build_object(
                'settlementId', sr.id::text,
                'settlementType', sr.settlement_type,
                'approvalStatus', sr.approval_status,
                'settlementAmount', sr.settlement_amount,
                'triggerEvent', sr.trigger_event,
                'createdAt', sr.created_at
            )
        )::jsonb AS requests
        FROM financial_schema.settlement_requests sr
        JOIN escrow_data ed ON sr.escrow_id = ed.escrow_id
        WHERE sr.is_deleted = FALSE
    )
    SELECT jsonb_build_object(
        'escrow', row_to_json(escrow_data)::jsonb,
        'contract', coalesce((SELECT jsonb_build_object(
            'contractId', cd.contract_id,
            'bookingId', cd.booking_id,
            'acceptanceStatus', cd.acceptance_status,
            'baseAmount', cd.base_amount,
            'currency', cd.contract_currency
        ) FROM contract_data cd), '{}'::jsonb),
        'booking', coalesce((SELECT jsonb_build_object(
            'bookingId', bd.booking_id,
            'shipperId', bd.shipper_id,
            'transporterId', bd.transporter_id,
            'bookingStatus', bd.booking_status
        ) FROM booking_data bd), '{}'::jsonb),
        'paymentIntents', COALESCE((SELECT intents FROM payment_intent_data), '[]'::jsonb),
        'settlementRequests', COALESCE((SELECT requests FROM settlement_req_data), '[]'::jsonb)
    ) INTO result
    FROM escrow_data;

    IF result IS NULL THEN
        RETURN jsonb_build_object('error', 'ESCROW_NOT_FOUND', 'code', 'ERR_404');
    END IF;

    RETURN result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_escrow_with_details(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_escrow_with_details(UUID) FROM anon;
REVOKE ALL ON FUNCTION public.get_escrow_with_details(UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.get_escrow_with_details(UUID) TO authenticated;

COMMENT ON FUNCTION public.get_escrow_with_details(UUID) IS
  'I-7.1: authorized read of an escrow with contract/booking/payment/settlement detail.
   Caller must be escrow creator, booking shipper/transporter, or ADMIN/SUPER_ADMIN/MODERATOR.';

-- ============================================================================
-- SECTION 4: SECDEF FUNCTION — update_platform_fee_config()
-- ============================================================================
-- SUPER_ADMIN only. Validates 0 <= fee <= 50 and versions the single live row
-- in place (UNIQUE(key) in the live schema forbids a second configuration row).
-- The existing financial audit trigger records the change.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_platform_fee_config(
    p_fee_percentage DECIMAL(5,2),
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_caller UUID;
    v_user_role TEXT;
    v_existing financial_schema.platform_fee_config%ROWTYPE;
    v_new_version INTEGER;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    -- Platform role resolver, not the transport JWT role claim
    v_user_role := COALESCE(public.effective_user_role(), '');
    IF v_user_role <> 'SUPER_ADMIN' THEN
        RAISE EXCEPTION 'ACCESS_DENIED_FEE_CONFIG: only SUPER_ADMIN may modify platform fee configuration';
    END IF;

    IF p_fee_percentage IS NULL OR p_fee_percentage < 0 OR p_fee_percentage > 50 THEN
        RAISE EXCEPTION 'INVALID_FEE_PERCENTAGE: fee must be between 0 and 50, got %', p_fee_percentage;
    END IF;

    SELECT * INTO v_existing
    FROM financial_schema.platform_fee_config
    WHERE key = 'default_platform_fee' AND is_deleted = FALSE
    ORDER BY effective_from DESC
    LIMIT 1
    FOR UPDATE;

    IF v_existing.id IS NULL THEN
        RAISE EXCEPTION 'FEE_CONFIG_NOT_FOUND: no active platform fee configuration found';
    END IF;

    IF v_existing.fee_percentage = p_fee_percentage THEN
        RETURN jsonb_build_object(
            'success', true,
            'action', 'fee_config_already_set',
            'feePercentage', p_fee_percentage,
            'message', 'Fee percentage already set to this value. Returned idempotently.'
        );
    END IF;

    v_new_version := COALESCE(v_existing.version, 1) + 1;

    UPDATE financial_schema.platform_fee_config
    SET fee_percentage = p_fee_percentage,
        effective_from = now(),
        updated_at = now(),
        version = v_new_version,
        updated_by = v_caller,
        correlation_id = p_correlation_id
    WHERE id = v_existing.id;

    IF NOT EXISTS (
        SELECT 1 FROM financial_schema.platform_fee_config
        WHERE id = v_existing.id
          AND fee_percentage = p_fee_percentage
          AND version = v_new_version
    ) THEN
        RAISE EXCEPTION 'POST_STATE_FAILED: platform fee configuration was not updated';
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'action', 'fee_config_updated',
        'feePercentage', p_fee_percentage,
        'updatedBy', v_caller::text,
        'effectiveFrom', now()::text,
        'newVersion', v_new_version,
        'message', 'Platform fee updated. New rate effective immediately.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.update_platform_fee_config(DECIMAL, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.update_platform_fee_config(DECIMAL, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.update_platform_fee_config(DECIMAL, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.update_platform_fee_config(DECIMAL, UUID) TO authenticated;

COMMENT ON FUNCTION public.update_platform_fee_config(DECIMAL, UUID) IS
  'I-7.1: SUPER_ADMIN-only, validated (0-50) in-place versioned update of the platform fee.
   Uses effective_user_role(), not the JWT role claim, and preserves the audit trigger.';

-- ============================================================================
-- SECTION 5: Post-state assertions — new functions, grants and I-6 protection
-- ============================================================================
DO $i7_post$
DECLARE
    v_def TEXT;
BEGIN
    -- 5.1 All four functions exist with the intended signatures.
    IF to_regprocedure('public.initiate_payment_intent(uuid,character varying,uuid)') IS NULL THEN
        RAISE EXCEPTION '082 POST: initiate_payment_intent is absent';
    END IF;
    IF to_regprocedure('public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)') IS NULL THEN
        RAISE EXCEPTION '082 POST: confirm_payment_via_webhook is absent';
    END IF;
    IF to_regprocedure('public.get_escrow_with_details(uuid)') IS NULL THEN
        RAISE EXCEPTION '082 POST: get_escrow_with_details is absent';
    END IF;
    IF to_regprocedure('public.update_platform_fee_config(numeric,uuid)') IS NULL THEN
        RAISE EXCEPTION '082 POST: update_platform_fee_config is absent';
    END IF;

    -- 5.2 All four are SECURITY DEFINER with a pinned search_path.
    IF EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public'
          AND p.proname IN ('initiate_payment_intent','confirm_payment_via_webhook',
                            'get_escrow_with_details','update_platform_fee_config')
          AND (NOT p.prosecdef
               OR NOT (p.proconfig @> ARRAY['search_path=pg_catalog, public']))
    ) THEN
        RAISE EXCEPTION '082 POST: a restored function is not SECDEF with the pinned search_path';
    END IF;

    -- 5.3 Least-privilege grants.
    IF has_function_privilege('anon','public.initiate_payment_intent(uuid,character varying,uuid)','EXECUTE')
       OR has_function_privilege('service_role','public.initiate_payment_intent(uuid,character varying,uuid)','EXECUTE')
       OR NOT has_function_privilege('authenticated','public.initiate_payment_intent(uuid,character varying,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '082 POST: initiate_payment_intent grants are not the intended set';
    END IF;

    IF has_function_privilege('anon','public.get_escrow_with_details(uuid)','EXECUTE')
       OR has_function_privilege('service_role','public.get_escrow_with_details(uuid)','EXECUTE')
       OR NOT has_function_privilege('authenticated','public.get_escrow_with_details(uuid)','EXECUTE') THEN
        RAISE EXCEPTION '082 POST: get_escrow_with_details grants are not the intended set';
    END IF;

    IF has_function_privilege('anon','public.update_platform_fee_config(numeric,uuid)','EXECUTE')
       OR has_function_privilege('service_role','public.update_platform_fee_config(numeric,uuid)','EXECUTE')
       OR NOT has_function_privilege('authenticated','public.update_platform_fee_config(numeric,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '082 POST: update_platform_fee_config grants are not the intended set';
    END IF;

    IF has_function_privilege('anon','public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)','EXECUTE')
       OR has_function_privilege('authenticated','public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)','EXECUTE')
       OR NOT has_function_privilege('service_role','public.confirm_payment_via_webhook(uuid,character varying,character varying,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '082 POST: confirm_payment_via_webhook grants are not the intended set';
    END IF;

    -- 5.4 I-6 non-regression: execute_settlement retains the contract gate,
    -- the ADMIN/SUPER_ADMIN authority and the explicit MODERATOR exclusion.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'execute_settlement';

    IF v_def IS NULL THEN
        RAISE EXCEPTION '082 POST: execute_settlement disappeared';
    END IF;
    IF position('CONTRACT_NOT_COMPLETED' in v_def) = 0 THEN
        RAISE EXCEPTION '082 POST: execute_settlement lost the D-I6-02 contract gate';
    END IF;
    IF position('OR v_role IN (''ADMIN'', ''SUPER_ADMIN'')' in v_def) = 0 THEN
        RAISE EXCEPTION '082 POST: execute_settlement lost ADMIN/SUPER_ADMIN financial authority';
    END IF;
    IF position('''ADMIN'', ''SUPER_ADMIN'', ''MODERATOR''' in v_def) > 0 THEN
        RAISE EXCEPTION '082 POST: execute_settlement re-admitted MODERATOR';
    END IF;
    IF position('RELEASE_ELIGIBLE' in v_def) = 0 THEN
        RAISE EXCEPTION '082 POST: execute_settlement lost the RELEASE_ELIGIBLE transition';
    END IF;
    IF has_function_privilege('anon','public.execute_settlement(uuid,uuid)','EXECUTE')
       OR has_function_privilege('service_role','public.execute_settlement(uuid,uuid)','EXECUTE')
       OR NOT has_function_privilege('authenticated','public.execute_settlement(uuid,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '082 POST: execute_settlement EXECUTE grants changed';
    END IF;

    -- 5.5 I-6 non-regression: approve_settlement remains SUPER_ADMIN-only.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'approve_settlement';

    IF v_def IS NULL OR position('v_user_role <> ''SUPER_ADMIN''' in v_def) = 0 THEN
        RAISE EXCEPTION '082 POST: approve_settlement lost its SUPER_ADMIN-only authority';
    END IF;
    IF has_function_privilege('anon','public.approve_settlement(uuid,uuid)','EXECUTE')
       OR has_function_privilege('service_role','public.approve_settlement(uuid,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '082 POST: approve_settlement grants widened';
    END IF;

    -- 5.6 I-6 non-regression: create_settlement_request retains the contract gate.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'create_settlement_request';

    IF v_def IS NULL OR position('CONTRACT_NOT_COMPLETED' in v_def) = 0 THEN
        RAISE EXCEPTION '082 POST: create_settlement_request lost the D-I6-02 contract gate';
    END IF;
    -- NOTE: the live create_settlement_request ACL (080 baseline) still includes
    -- PUBLIC/anon/service_role EXECUTE. That is a pre-existing I-6 condition and
    -- is deliberately NOT modified by this payment-restoration migration; its
    -- in-function authorization gate remains the enforced control.

    -- 5.7 Existing RLS and append-only ledger protections are untouched.
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.financial_ledger_entries'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.payment_intents'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.escrow_records'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.platform_fee_config'::regclass) THEN
        RAISE EXCEPTION '082 POST: financial RLS is not enabled';
    END IF;
END
$i7_post$;

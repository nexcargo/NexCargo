-- ============================================================================
-- NexCargo Migration 089 - I-7.4.1 Refund Authority & Settlement Boundary
--
-- Scope (LA-authorized):
--   1. Dedicated financial_schema.refund_instructions model.
--   2. Refund request / authorize / reject operations, ADMIN/SUPER_ADMIN only for
--      authorization and rejection; MODERATOR excluded from every financial
--      refund path.
--   3. Refund amounts bounded by the original externally confirmed payment and
--      the remaining refundable balance (row-locked, concurrency-safe).
--   4. REFUND is removed from the generic settlement workflow at every boundary:
--      create_settlement_request(), execute_settlement() and
--      confirm_settlement_via_webhook() reject it.
--   5. logistics_schema.refund_coordinations no longer grants MODERATOR
--      financial management.
--
-- Not implemented here (I-7.4.2): provider submission, external refund
-- confirmation, refund ledger movement. No refund can be marked externally
-- confirmed or executed by this migration; the confirmation columns are present
-- but unreachable from ordinary creation/authorization.
--
-- Governing authority:
--   PROMPT 0 v1.3 PERMISSION RULES: Moderators investigate only; no financial
--     edits. Only ADMIN/SUPER_ADMIN exercise financial authority.
--   MOD-005 / MOD-013: RELEASED means externally confirmed execution; REFUND has
--     its own authorization and is not mapped to PARTIAL_RELEASE.
--   ESS-001F: NexCargo never custodies or executes customer funds.
--
-- ROLLBACK (forward-only file; only with LA authorization):
--   Restore 088 definitions of execute_settlement,
--   confirm_settlement_via_webhook and create_settlement_request; restore the
--   013 refund_coordinations policy; DROP TABLE financial_schema.refund_instructions;
--   DELETE FROM supabase_migrations.schema_migrations
--     WHERE name = '089_i741_refund_authority';
-- ============================================================================

-- ============================================================
-- SECTION 0: Preconditions
-- ============================================================
DO $i741_pre$
BEGIN
  IF to_regprocedure('public.execute_settlement(uuid,uuid)') IS NULL
     OR to_regprocedure('public.confirm_settlement_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)') IS NULL
     OR to_regprocedure('public.create_settlement_request(uuid,varchar,varchar,numeric,uuid)') IS NULL THEN
    RAISE EXCEPTION '089 PRE: a required I-7-FIN-01 function is absent';
  END IF;
  IF to_regclass('financial_schema.escrow_records') IS NULL
     OR to_regclass('financial_schema.payment_intents') IS NULL
     OR to_regclass('logistics_schema.refund_coordinations') IS NULL
     OR to_regclass('logistics_schema.dispute_cases') IS NULL THEN
    RAISE EXCEPTION '089 PRE: a required financial/logistics table is absent';
  END IF;
  IF to_regclass('financial_schema.refund_instructions') IS NOT NULL THEN
    RAISE EXCEPTION '089 PRE: financial_schema.refund_instructions already exists';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'effective_user_role'
  ) THEN
    RAISE EXCEPTION '089 PRE: public.effective_user_role() is absent';
  END IF;
  IF EXISTS (
    SELECT 1 FROM financial_schema.settlement_requests
    WHERE settlement_type = 'REFUND' AND is_deleted = FALSE
  ) THEN
    RAISE EXCEPTION '089 PRE: historic REFUND settlement_requests exist and require separate treatment before this migration';
  END IF;
END
$i741_pre$;

-- ============================================================
-- SECTION 1: Dedicated refund instruction model
-- ============================================================
CREATE TABLE financial_schema.refund_instructions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  refund_reference VARCHAR(64) NOT NULL UNIQUE,
  escrow_id UUID NOT NULL REFERENCES financial_schema.escrow_records(id),
  payment_intent_id UUID NOT NULL REFERENCES financial_schema.payment_intents(id),
  dispute_id UUID REFERENCES logistics_schema.dispute_cases(id),
  refund_type VARCHAR(20) NOT NULL CHECK (refund_type IN ('FULL', 'PARTIAL')),
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  currency VARCHAR(3) NOT NULL CHECK (char_length(currency) = 3),
  recipient_id UUID NOT NULL REFERENCES auth.users(id),
  status VARCHAR(30) NOT NULL DEFAULT 'REQUESTED'
    CHECK (status IN (
      'REQUESTED',
      'AUTHORIZED',
      'REJECTED',
      'AWAITING_EXTERNAL_CONFIRMATION',
      'CONFIRMED',
      'FAILED'
    )),
  idempotency_key VARCHAR(128) NOT NULL,
  authorized_by UUID REFERENCES auth.users(id),
  authorized_at TIMESTAMPTZ,
  rejected_by UUID REFERENCES auth.users(id),
  rejected_at TIMESTAMPTZ,
  rejection_reason TEXT,
  external_execution_reference VARCHAR(255),
  external_confirmation_status VARCHAR(20)
    CHECK (external_confirmation_status IS NULL OR external_confirmation_status IN ('CONFIRMED', 'FAILED')),
  confirmed_at TIMESTAMPTZ,
  created_by UUID NOT NULL REFERENCES auth.users(id),
  updated_by UUID REFERENCES auth.users(id),
  correlation_id UUID,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  version INTEGER NOT NULL DEFAULT 1,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT refund_instructions_status_authority_check CHECK (
    status <> 'AUTHORIZED'
    OR (authorized_by IS NOT NULL AND authorized_at IS NOT NULL)
  ),
  CONSTRAINT refund_instructions_status_rejection_check CHECK (
    status <> 'REJECTED'
    OR (rejected_by IS NOT NULL AND rejected_at IS NOT NULL AND rejection_reason IS NOT NULL)
  ),
  CONSTRAINT refund_instructions_status_confirmation_check CHECK (
    status <> 'CONFIRMED'
    OR (
      external_confirmation_status = 'CONFIRMED'
      AND confirmed_at IS NOT NULL
      AND external_execution_reference IS NOT NULL
    )
  ),
  CONSTRAINT refund_instructions_idempotency_unique UNIQUE (created_by, idempotency_key)
);

CREATE INDEX idx_refund_instructions_escrow ON financial_schema.refund_instructions(escrow_id);
CREATE INDEX idx_refund_instructions_payment_intent ON financial_schema.refund_instructions(payment_intent_id);
CREATE INDEX idx_refund_instructions_status ON financial_schema.refund_instructions(status);

COMMENT ON TABLE financial_schema.refund_instructions IS
  'I-7.4.1: dedicated refund authorization record. Creation and authorization never imply external execution; only a future provider-confirmation RPC (I-7.4.2) may set CONFIRMED.';

-- Audit trail: reuse the financial audit trigger used by the other financial tables.
CREATE TRIGGER trg_refund_instructions_financial_audit
  AFTER INSERT OR UPDATE OR DELETE ON financial_schema.refund_instructions
  FOR EACH ROW EXECUTE FUNCTION financial_schema.audit_financial_change();

-- RLS: participants may read their own escrow refunds; governance reads all.
-- Writes are reserved to the SECURITY DEFINER RPCs below.
ALTER TABLE financial_schema.refund_instructions ENABLE ROW LEVEL SECURITY;

CREATE POLICY "refund_instructions_read" ON financial_schema.refund_instructions
  FOR SELECT TO authenticated
  USING (
    public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN')
    OR created_by = auth.uid()
    OR EXISTS (
      SELECT 1
      FROM financial_schema.escrow_records e
      JOIN logistics_schema.contracts c ON c.id = e.contract_id
      JOIN logistics_schema.bookings b ON b.id = c.booking_id
      WHERE e.id = refund_instructions.escrow_id
        AND (b.shipper_id = auth.uid() OR b.transporter_id = auth.uid())
    )
  );

REVOKE ALL ON TABLE financial_schema.refund_instructions FROM PUBLIC;
REVOKE ALL ON TABLE financial_schema.refund_instructions FROM anon;
REVOKE ALL ON TABLE financial_schema.refund_instructions FROM authenticated;
REVOKE ALL ON TABLE financial_schema.refund_instructions FROM service_role;
GRANT SELECT ON TABLE financial_schema.refund_instructions TO authenticated;
GRANT SELECT ON TABLE financial_schema.refund_instructions TO service_role;

-- ============================================================
-- SECTION 2: refund_coordinations — remove MODERATOR financial access
-- ============================================================
DROP POLICY IF EXISTS "Moderator admin full refund coordination access" ON logistics_schema.refund_coordinations;

CREATE POLICY "Refund coordination financial governance access" ON logistics_schema.refund_coordinations
  FOR ALL TO authenticated
  USING (public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN'))
  WITH CHECK (public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN'));

GRANT SELECT ON TABLE logistics_schema.refund_coordinations TO authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE logistics_schema.refund_coordinations FROM anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE logistics_schema.refund_coordinations FROM authenticated;

-- ============================================================
-- SECTION 3: create_refund_request — request stage only
-- ============================================================
CREATE OR REPLACE FUNCTION public.create_refund_request(
    p_escrow_id UUID,
    p_payment_intent_id UUID,
    p_refund_type VARCHAR,
    p_amount NUMERIC,
    p_recipient_id UUID,
    p_idempotency_key VARCHAR,
    p_dispute_id UUID DEFAULT NULL::uuid,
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
    v_intent financial_schema.payment_intents%ROWTYPE;
    v_dispute logistics_schema.dispute_cases%ROWTYPE;
    v_existing financial_schema.refund_instructions%ROWTYPE;
    v_id UUID;
    v_reference TEXT;
    v_reserved NUMERIC(12,2);
    v_remaining NUMERIC(12,2);
    v_is_participant BOOLEAN := FALSE;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), public.effective_marketplace_role(), '');

    IF UPPER(COALESCE(p_refund_type, '')) NOT IN ('FULL', 'PARTIAL') THEN
        RAISE EXCEPTION 'INVALID_REFUND_TYPE: % is not a supported refund type', p_refund_type;
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'INVALID_REFUND_AMOUNT: refund amount must be positive';
    END IF;
    IF p_idempotency_key IS NULL OR btrim(p_idempotency_key) = '' OR length(p_idempotency_key) > 128 THEN
        RAISE EXCEPTION 'INVALID_IDEMPOTENCY_KEY: an idempotency key of 1..128 characters is required';
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found', p_escrow_id;
    END IF;
    IF v_escrow.contract_id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: escrow % has no associated contract', p_escrow_id;
    END IF;

    SELECT * INTO v_contract
    FROM logistics_schema.contracts
    WHERE id = v_escrow.contract_id AND is_deleted = FALSE;

    IF v_contract.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: contract % referenced by escrow % not found', v_escrow.contract_id, p_escrow_id;
    END IF;

    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references a missing booking', v_contract.id;
    END IF;

    v_is_participant := COALESCE(v_caller = v_booking.shipper_id OR v_caller = v_booking.transporter_id, FALSE);
    IF NOT v_is_participant AND v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only an escrow participant, ADMIN or SUPER_ADMIN may request a refund';
    END IF;

    -- Idempotent replay by the same caller.
    SELECT * INTO v_existing
    FROM financial_schema.refund_instructions
    WHERE created_by = v_caller
      AND idempotency_key = p_idempotency_key
      AND is_deleted = FALSE
    FOR UPDATE;

    IF v_existing.id IS NOT NULL THEN
        IF v_existing.escrow_id IS DISTINCT FROM p_escrow_id
           OR v_existing.payment_intent_id IS DISTINCT FROM p_payment_intent_id
           OR v_existing.refund_type IS DISTINCT FROM UPPER(p_refund_type)
           OR v_existing.amount IS DISTINCT FROM p_amount
           OR v_existing.recipient_id IS DISTINCT FROM p_recipient_id
           OR v_existing.dispute_id IS DISTINCT FROM p_dispute_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED: idempotency key belongs to a different refund request';
        END IF;
        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'refund_request_exists',
            'refund_id', v_existing.id::text,
            'refund_reference', v_existing.refund_reference,
            'status', v_existing.status,
            'amount', v_existing.amount,
            'currency', v_existing.currency,
            'funds_moved', FALSE,
            'message', 'Refund request already exists for this idempotency key.'
        );
    END IF;

    SELECT * INTO v_intent
    FROM financial_schema.payment_intents
    WHERE id = p_payment_intent_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_intent.id IS NULL THEN
        RAISE EXCEPTION 'PAYMENT_INTENT_NOT_FOUND: payment intent % not found', p_payment_intent_id;
    END IF;
    IF v_intent.escrow_id IS DISTINCT FROM p_escrow_id THEN
        RAISE EXCEPTION 'PAYMENT_ESCROW_MISMATCH: payment intent % does not belong to escrow %', p_payment_intent_id, p_escrow_id;
    END IF;
    IF v_intent.status <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'ORIGINAL_PAYMENT_NOT_CONFIRMED: payment intent % is in status %; only externally confirmed payments may be refunded',
            p_payment_intent_id, v_intent.status;
    END IF;
    IF UPPER(COALESCE(v_intent.currency, '')) IS DISTINCT FROM UPPER(COALESCE(v_escrow.currency, '')) THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: payment intent currency % does not match escrow currency %',
            v_intent.currency, v_escrow.currency;
    END IF;
    IF p_recipient_id IS DISTINCT FROM v_booking.shipper_id THEN
        RAISE EXCEPTION 'INVALID_REFUND_RECIPIENT: refunds are payable to the booking shipper %', v_booking.shipper_id;
    END IF;

    IF p_dispute_id IS NOT NULL THEN
        SELECT * INTO v_dispute
        FROM logistics_schema.dispute_cases
        WHERE id = p_dispute_id AND is_deleted = FALSE;

        IF v_dispute.id IS NULL THEN
            RAISE EXCEPTION 'DISPUTE_NOT_FOUND: dispute % not found', p_dispute_id;
        END IF;
        IF v_dispute.related_escrow_id IS DISTINCT FROM p_escrow_id THEN
            RAISE EXCEPTION 'DISPUTE_ESCROW_MISMATCH: dispute % does not belong to escrow %', p_dispute_id, p_escrow_id;
        END IF;
        IF v_dispute.status <> 'RESOLVED'
           OR v_dispute.decision_timestamp IS NULL
           OR v_dispute.resolution_outcome NOT IN ('REFUND_TO_SHIPPER', 'SPLIT_SETTLEMENT') THEN
            RAISE EXCEPTION 'DISPUTE_DOES_NOT_SUPPORT_REFUND: dispute % has no recorded decision supporting a refund', p_dispute_id;
        END IF;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_reserved
    FROM financial_schema.refund_instructions
    WHERE payment_intent_id = p_payment_intent_id
      AND is_deleted = FALSE
      AND status IN ('AUTHORIZED', 'AWAITING_EXTERNAL_CONFIRMATION', 'CONFIRMED');

    v_remaining := v_intent.amount - v_reserved;

    IF v_remaining <= 0 THEN
        RAISE EXCEPTION 'REFUNDABLE_BALANCE_EXHAUSTED: payment intent % has no remaining refundable balance', p_payment_intent_id;
    END IF;
    IF p_amount > v_remaining THEN
        RAISE EXCEPTION 'REFUND_EXCEEDS_REFUNDABLE_BALANCE: requested % exceeds remaining refundable balance %',
            p_amount, v_remaining;
    END IF;
    IF UPPER(p_refund_type) = 'FULL' AND p_amount <> v_remaining THEN
        RAISE EXCEPTION 'FULL_REFUND_AMOUNT_MISMATCH: a FULL refund must equal the remaining refundable balance %', v_remaining;
    END IF;

    v_id := gen_random_uuid();
    v_reference := 'RFD-' || v_id::text;

    INSERT INTO financial_schema.refund_instructions (
        id, refund_reference, escrow_id, payment_intent_id, dispute_id,
        refund_type, amount, currency, recipient_id, status, idempotency_key,
        created_by, correlation_id, version, is_deleted
    ) VALUES (
        v_id, v_reference, p_escrow_id, p_payment_intent_id, p_dispute_id,
        UPPER(p_refund_type), p_amount, v_intent.currency, p_recipient_id, 'REQUESTED', p_idempotency_key,
        v_caller, p_correlation_id, 1, FALSE
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'refund_request_created',
        'refund_id', v_id::text,
        'refund_reference', v_reference,
        'escrow_id', p_escrow_id::text,
        'payment_intent_id', p_payment_intent_id::text,
        'status', 'REQUESTED',
        'refund_type', UPPER(p_refund_type),
        'amount', p_amount,
        'currency', v_intent.currency,
        'recipient_id', p_recipient_id::text,
        'remaining_refundable_before', v_remaining,
        'funds_moved', FALSE,
        'external_execution', 'NOT_SUBMITTED',
        'message', 'Refund request recorded. It requires ADMIN or SUPER_ADMIN authorization before any external execution.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) TO authenticated;

COMMENT ON FUNCTION public.create_refund_request(UUID, UUID, VARCHAR, NUMERIC, UUID, VARCHAR, UUID, UUID) IS
  'I-7.4.1: records a refund request bounded by the original externally confirmed payment. Authorizes and moves no funds.';

-- ============================================================
-- SECTION 4: authorize_refund_request — ADMIN/SUPER_ADMIN only
-- ============================================================
CREATE OR REPLACE FUNCTION public.authorize_refund_request(
    p_refund_id UUID,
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
    v_refund financial_schema.refund_instructions%ROWTYPE;
    v_intent financial_schema.payment_intents%ROWTYPE;
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_contract logistics_schema.contracts%ROWTYPE;
    v_booking logistics_schema.bookings%ROWTYPE;
    v_reserved NUMERIC(12,2);
    v_remaining NUMERIC(12,2);
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may authorize a refund';
    END IF;

    SELECT * INTO v_refund
    FROM financial_schema.refund_instructions
    WHERE id = p_refund_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_refund.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_NOT_FOUND: refund % not found', p_refund_id;
    END IF;

    IF v_refund.status = 'AUTHORIZED' THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'refund_already_authorized',
            'refund_id', v_refund.id::text,
            'status', v_refund.status,
            'amount', v_refund.amount,
            'currency', v_refund.currency,
            'funds_moved', FALSE,
            'external_execution', 'AWAITING_EXTERNAL_CONFIRMATION',
            'message', 'Refund already authorized. Returned idempotently.'
        );
    END IF;

    IF v_refund.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status % and cannot be authorized', p_refund_id, v_refund.status;
    END IF;

    SELECT * INTO v_intent
    FROM financial_schema.payment_intents
    WHERE id = v_refund.payment_intent_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_intent.id IS NULL OR v_intent.status <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'ORIGINAL_PAYMENT_NOT_CONFIRMED: refund % references a payment that is not externally confirmed', p_refund_id;
    END IF;

    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = v_refund.escrow_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % for refund % not found', v_refund.escrow_id, p_refund_id;
    END IF;
    IF v_intent.escrow_id IS DISTINCT FROM v_escrow.id THEN
        RAISE EXCEPTION 'PAYMENT_ESCROW_MISMATCH: payment intent % does not belong to escrow %', v_intent.id, v_escrow.id;
    END IF;
    IF UPPER(COALESCE(v_intent.currency, '')) IS DISTINCT FROM UPPER(COALESCE(v_escrow.currency, '')) THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: refund currency % does not match escrow currency %', v_intent.currency, v_escrow.currency;
    END IF;

    SELECT * INTO v_contract
    FROM logistics_schema.contracts
    WHERE id = v_escrow.contract_id AND is_deleted = FALSE;

    IF v_contract.id IS NULL THEN
        RAISE EXCEPTION 'CONTRACT_NOT_FOUND: escrow % has no contract', v_escrow.id;
    END IF;

    SELECT * INTO v_booking
    FROM logistics_schema.bookings
    WHERE id = v_contract.booking_id AND is_deleted = FALSE;

    IF v_booking.id IS NULL THEN
        RAISE EXCEPTION 'BOOKING_NOT_FOUND: contract % references a missing booking', v_contract.id;
    END IF;
    IF v_refund.recipient_id IS DISTINCT FROM v_booking.shipper_id THEN
        RAISE EXCEPTION 'INVALID_REFUND_RECIPIENT: refund % is not payable to the booking shipper', p_refund_id;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_reserved
    FROM financial_schema.refund_instructions
    WHERE payment_intent_id = v_refund.payment_intent_id
      AND is_deleted = FALSE
      AND id <> v_refund.id
      AND status IN ('AUTHORIZED', 'AWAITING_EXTERNAL_CONFIRMATION', 'CONFIRMED');

    v_remaining := v_intent.amount - v_reserved;

    IF v_refund.amount > v_remaining THEN
        RAISE EXCEPTION 'REFUND_EXCEEDS_REFUNDABLE_BALANCE: authorized amount % exceeds remaining refundable balance %',
            v_refund.amount, v_remaining;
    END IF;
    IF v_refund.refund_type = 'FULL' AND v_refund.amount <> v_remaining THEN
        RAISE EXCEPTION 'FULL_REFUND_AMOUNT_MISMATCH: a FULL refund must equal the remaining refundable balance %', v_remaining;
    END IF;

    UPDATE financial_schema.refund_instructions
    SET status = 'AUTHORIZED',
        authorized_by = v_caller,
        authorized_at = now(),
        updated_at = now(),
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = COALESCE(version, 1) + 1
    WHERE id = p_refund_id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'refund_authorized',
        'refund_id', p_refund_id::text,
        'refund_reference', v_refund.refund_reference,
        'status', 'AUTHORIZED',
        'authorized_by', v_caller::text,
        'amount', v_refund.amount,
        'currency', v_refund.currency,
        'remaining_refundable_after', v_remaining - v_refund.amount,
        'funds_moved', FALSE,
        'external_execution', 'AWAITING_EXTERNAL_CONFIRMATION',
        'message', 'Refund authorized. No funds have moved; external execution and confirmation belong to I-7.4.2.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.authorize_refund_request(UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.authorize_refund_request(UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.authorize_refund_request(UUID, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.authorize_refund_request(UUID, UUID) TO authenticated;

COMMENT ON FUNCTION public.authorize_refund_request(UUID, UUID) IS
  'I-7.4.1: ADMIN/SUPER_ADMIN refund authorization. Records authority only; no ledger entry, no escrow release, no external execution.';

-- ============================================================
-- SECTION 5: reject_refund_request — ADMIN/SUPER_ADMIN only
-- ============================================================
CREATE OR REPLACE FUNCTION public.reject_refund_request(
    p_refund_id UUID,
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
    v_refund financial_schema.refund_instructions%ROWTYPE;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may reject a refund';
    END IF;

    IF p_reason IS NULL OR btrim(p_reason) = '' OR length(p_reason) > 500 THEN
        RAISE EXCEPTION 'INVALID_REJECTION_REASON: a reason of 1..500 characters is required';
    END IF;

    SELECT * INTO v_refund
    FROM financial_schema.refund_instructions
    WHERE id = p_refund_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_refund.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_NOT_FOUND: refund % not found', p_refund_id;
    END IF;

    IF v_refund.status = 'REJECTED' THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'refund_already_rejected',
            'refund_id', v_refund.id::text,
            'status', v_refund.status,
            'funds_moved', FALSE,
            'message', 'Refund already rejected. Returned idempotently.'
        );
    END IF;

    IF v_refund.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status % and cannot be rejected', p_refund_id, v_refund.status;
    END IF;

    UPDATE financial_schema.refund_instructions
    SET status = 'REJECTED',
        rejected_by = v_caller,
        rejected_at = now(),
        rejection_reason = btrim(p_reason),
        updated_at = now(),
        updated_by = v_caller,
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        version = COALESCE(version, 1) + 1
    WHERE id = p_refund_id AND is_deleted = FALSE;

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'refund_rejected',
        'refund_id', p_refund_id::text,
        'refund_reference', v_refund.refund_reference,
        'status', 'REJECTED',
        'rejected_by', v_caller::text,
        'funds_moved', FALSE,
        'message', 'Refund rejected. No financial movement occurred.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.reject_refund_request(UUID, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reject_refund_request(UUID, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.reject_refund_request(UUID, TEXT, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.reject_refund_request(UUID, TEXT, UUID) TO authenticated;

COMMENT ON FUNCTION public.reject_refund_request(UUID, TEXT, UUID) IS
  'I-7.4.1: ADMIN/SUPER_ADMIN refund rejection with a recorded reason. No financial movement.';

-- ============================================================
-- SECTION 6: settlement boundary — REFUND never enters settlement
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

    -- I-7.4.1: refunds are not settlements. Reject before any idempotent
    -- completion path so a refund can never be recorded as an external release.
    IF v_settlement.settlement_type = 'REFUND' THEN
        RAISE EXCEPTION 'REFUND_NOT_SETTLEMENT: settlement request % has type REFUND; use the dedicated refund workflow', p_settlement_id;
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
  'I-7-FIN-01 + I-7.4.1: issues a settlement instruction and rejects REFUND settlement types. It does NOT execute funds.';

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

    -- I-7.4.1: settlement confirmation can never execute a refund.
    IF v_settlement.settlement_type = 'REFUND' THEN
        RAISE EXCEPTION 'REFUND_NOT_SETTLEMENT: settlement request % has type REFUND; refunds cannot be confirmed through the settlement path', p_settlement_id;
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
        WHEN v_settlement.settlement_type = 'MILESTONE' THEN 'PARTIAL_RELEASE'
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
  'I-7-FIN-01 + I-7.4.1: the only path that may complete a settlement; rejects REFUND settlement types. Service-role webhook ingress only.';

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

    -- I-7.4.1: refunds are a dedicated workflow, never a settlement type.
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

REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) TO authenticated;

COMMENT ON FUNCTION public.create_settlement_request(UUID, VARCHAR, VARCHAR, NUMERIC, UUID) IS
  'I-7-FIN-01 + I-7.4.1: creates a FULL/MILESTONE settlement request only. REFUND is rejected and must use the dedicated refund workflow.';

-- ============================================================
-- SECTION 7: Postconditions
-- ============================================================
DO $i741_post$
DECLARE
    v_def TEXT;
    v_hash TEXT;
    v_expected RECORD;
BEGIN
    -- 7.1 Refund table, constraints, RLS and least-privilege grants.
    IF to_regclass('financial_schema.refund_instructions') IS NULL THEN
        RAISE EXCEPTION '089 POST: financial_schema.refund_instructions is absent';
    END IF;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.refund_instructions'::regclass) THEN
        RAISE EXCEPTION '089 POST: RLS is not enabled on refund_instructions';
    END IF;
    IF has_table_privilege('anon', 'financial_schema.refund_instructions', 'INSERT')
       OR has_table_privilege('authenticated', 'financial_schema.refund_instructions', 'INSERT')
       OR has_table_privilege('authenticated', 'financial_schema.refund_instructions', 'UPDATE')
       OR has_table_privilege('authenticated', 'financial_schema.refund_instructions', 'DELETE')
       OR has_table_privilege('service_role', 'financial_schema.refund_instructions', 'INSERT')
       OR has_table_privilege('service_role', 'financial_schema.refund_instructions', 'UPDATE')
       OR has_table_privilege('service_role', 'financial_schema.refund_instructions', 'DELETE') THEN
        RAISE EXCEPTION '089 POST: refund_instructions exposes direct write privileges';
    END IF;
    IF NOT has_table_privilege('authenticated', 'financial_schema.refund_instructions', 'SELECT') THEN
        RAISE EXCEPTION '089 POST: authenticated cannot read refund_instructions under RLS';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'financial_schema' AND c.relname = 'refund_instructions'
          AND t.tgname = 'trg_refund_instructions_financial_audit' AND t.tgenabled <> 'D'
    ) THEN
        RAISE EXCEPTION '089 POST: refund audit trigger missing or disabled';
    END IF;

    -- 7.2 Refund RPCs are SECDEF, pinned, authenticated-only.
    FOR v_expected IN
        SELECT * FROM (VALUES
            ('create_refund_request', 'uuid,uuid,character varying,numeric,uuid,character varying,uuid,uuid', 'create'),
            ('authorize_refund_request', 'uuid,uuid', 'authorize'),
            ('reject_refund_request', 'uuid,text,uuid', 'reject')
        ) AS t(fn_name, signature, action)
    LOOP
        SELECT pg_get_functiondef(p.oid) INTO v_def
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = v_expected.fn_name;
        IF v_def IS NULL THEN
            RAISE EXCEPTION '089 POST: % is absent', v_expected.fn_name;
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'public' AND p.proname = v_expected.fn_name
              AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
        ) THEN
            RAISE EXCEPTION '089 POST: % is not SECDEF with a pinned search_path', v_expected.fn_name;
        END IF;
        IF has_function_privilege('anon', 'public.' || v_expected.fn_name || '(' || v_expected.signature || ')', 'EXECUTE')
           OR has_function_privilege('service_role', 'public.' || v_expected.fn_name || '(' || v_expected.signature || ')', 'EXECUTE')
           OR NOT has_function_privilege('authenticated', 'public.' || v_expected.fn_name || '(' || v_expected.signature || ')', 'EXECUTE') THEN
            RAISE EXCEPTION '089 POST: % grants are not the intended set', v_expected.fn_name;
        END IF;
    END LOOP;

    -- 7.3 Refund RPCs enforce governance, bounds and external-confirmation absence.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'authorize_refund_request';
    IF position('ACCESS_DENIED: only ADMIN or SUPER_ADMIN may authorize a refund' IN v_def) = 0
       OR position('REFUND_EXCEEDS_REFUNDABLE_BALANCE' IN v_def) = 0
       OR position('ORIGINAL_PAYMENT_NOT_CONFIRMED' IN v_def) = 0 THEN
        RAISE EXCEPTION '089 POST: refund authorization authority/bounds are incomplete';
    END IF;
    IF position('UPDATE financial_schema.escrow_records' IN v_def) > 0
       OR position('INSERT INTO financial_schema.financial_ledger_entries' IN v_def) > 0 THEN
        RAISE EXCEPTION '089 POST: refund authorization moves funds or escrow state';
    END IF;

    -- 7.4 REFUND is rejected by the settlement creation, instruction and confirmation paths.
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'execute_settlement';
    IF position('REFUND_NOT_SETTLEMENT' IN v_def) = 0 THEN
        RAISE EXCEPTION '089 POST: execute_settlement does not reject REFUND';
    END IF;
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'confirm_settlement_via_webhook';
    IF position('REFUND_NOT_SETTLEMENT' IN v_def) = 0 THEN
        RAISE EXCEPTION '089 POST: settlement confirmation does not reject REFUND';
    END IF;
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'create_settlement_request';
    IF position('REFUND_REQUIRES_DEDICATED_WORKFLOW' IN v_def) = 0 THEN
        RAISE EXCEPTION '089 POST: create_settlement_request does not reject REFUND';
    END IF;

    -- 7.5 refund_coordinations no longer names MODERATOR in its policy.
    IF EXISTS (
        SELECT 1 FROM pg_policy
        WHERE polrelid = 'logistics_schema.refund_coordinations'::regclass
          AND (COALESCE(pg_get_expr(polqual, polrelid), '') LIKE '%MODERATOR%'
               OR COALESCE(pg_get_expr(polwithcheck, polrelid), '') LIKE '%MODERATOR%')
    ) THEN
        RAISE EXCEPTION '089 POST: refund_coordinations still grants MODERATOR';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_policy
        WHERE polrelid = 'logistics_schema.refund_coordinations'::regclass
          AND COALESCE(pg_get_expr(polqual, polrelid), '') LIKE '%SUPER_ADMIN%'
    ) THEN
        RAISE EXCEPTION '089 POST: refund_coordinations governance policy missing';
    END IF;

    -- 7.6 Protected I-6/I-7 definitions and ACLs must be byte-identical to 088.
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
            RAISE EXCEPTION '089 POST: protected function % definition changed', v_expected.fn_name;
        END IF;
        SELECT md5(COALESCE(p.proacl::text, '')) INTO v_hash
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = v_expected.fn_name;
        IF v_hash IS DISTINCT FROM v_expected.acl_hash THEN
            RAISE EXCEPTION '089 POST: protected function % ACL changed', v_expected.fn_name;
        END IF;
    END LOOP;

    -- 7.7 RLS remains enabled on the core financial tables.
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.escrow_records'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.settlement_requests'::regclass)
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.financial_ledger_entries'::regclass) THEN
        RAISE EXCEPTION '089 POST: financial RLS is no longer enabled';
    END IF;
END
$i741_post$;

-- ============================================================================
-- NexCargo Migration 103 - I-7 WS2 Overfunding Detection
--
-- Final acceptance verification found that escrow_financial_position() capped
-- confirmed funding at the escrow amount:
--     confirmed_funding := LEAST(escrow.amount, SUM(confirmed/refunded intents))
-- When confirmed intents exceed the escrow amount the excess was silently
-- hidden. The cap is retained (refund/availability semantics depend on it) but
-- the excess is now explicit:
--     intent_total, overfunding_amount, funding_exceeds_escrow
--
-- Reconciliation can therefore report a discrepancy instead of treating the
-- capped value as fully reconciled.
--
-- Forward-only; replaces only public.escrow_financial_position(). No historical
-- row is modified and no protected I-6/I-7 function is touched.
-- ============================================================================

DO $ws2_overfunding_pre$
BEGIN
  IF to_regprocedure('public.escrow_financial_position(uuid,uuid)') IS NULL THEN
    RAISE EXCEPTION '103 PRE: escrow_financial_position is absent (096-101 not applied)';
  END IF;
END
$ws2_overfunding_pre$;
CREATE OR REPLACE FUNCTION public.escrow_financial_position(
    p_escrow_id UUID,
    p_exclude_settlement_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $fn$
DECLARE
    v_escrow financial_schema.escrow_records%ROWTYPE;
    v_funding NUMERIC(14,2);
    v_intent_total NUMERIC(14,2);
    v_overfunding NUMERIC(14,2);
    v_executed_settlements NUMERIC(14,2);
    v_reserved_settlements NUMERIC(14,2);
    v_confirmed_refunds_total NUMERIC(14,2);
    v_confirmed_refunds_funded NUMERIC(14,2);
    v_reserved_refunds_total NUMERIC(14,2);
    v_reserved_refunds_funded NUMERIC(14,2);
    v_recovery_outstanding NUMERIC(14,2);
    v_chargeback_open NUMERIC(14,2);
    v_chargeback_accepted NUMERIC(14,2);
    v_held NUMERIC(14,2);
    v_refundable NUMERIC(14,2);
    v_settleable NUMERIC(14,2);
BEGIN
    SELECT * INTO v_escrow
    FROM financial_schema.escrow_records
    WHERE id = p_escrow_id AND is_deleted = FALSE;

    IF v_escrow.id IS NULL THEN
        RAISE EXCEPTION 'ESCROW_NOT_FOUND: escrow % not found', p_escrow_id;
    END IF;

    -- Confirmed funding is historical. A fully refunded intent is still funding
    -- that was received and then paid back out; excluding REFUNDED would erase
    -- both sides of the movement and break conservation.
    SELECT COALESCE(SUM(amount), 0) INTO v_intent_total
    FROM financial_schema.payment_intents
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE
      AND status IN ('CONFIRMED', 'REFUNDED');

    v_funding := LEAST(v_escrow.amount, v_intent_total);
    v_overfunding := GREATEST(v_intent_total - v_escrow.amount, 0);

    SELECT COALESCE(SUM(COALESCE(authoritative_amount, settlement_amount)), 0)
    INTO v_executed_settlements
    FROM financial_schema.settlement_requests
    WHERE escrow_id = p_escrow_id
      AND approval_status = 'EXECUTED'
      AND is_deleted = FALSE;

    SELECT COALESCE(SUM(COALESCE(authoritative_amount, settlement_amount)), 0)
    INTO v_reserved_settlements
    FROM financial_schema.settlement_requests
    WHERE escrow_id = p_escrow_id
      AND approval_status = 'APPROVED'
      AND is_deleted = FALSE
      AND (p_exclude_settlement_id IS NULL OR id <> p_exclude_settlement_id);

    SELECT
      COALESCE(SUM(amount), 0),
      COALESCE(SUM(funded_refund_amount), 0)
    INTO v_confirmed_refunds_total, v_confirmed_refunds_funded
    FROM financial_schema.refund_instructions
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE
      AND status = 'CONFIRMED';

    SELECT
      COALESCE(SUM(amount), 0),
      COALESCE(SUM(funded_refund_amount), 0)
    INTO v_reserved_refunds_total, v_reserved_refunds_funded
    FROM financial_schema.refund_instructions
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE
      AND status IN ('AUTHORIZED', 'AWAITING_EXTERNAL_CONFIRMATION');

    SELECT COALESCE(SUM(amount - recovered_amount), 0) INTO v_recovery_outstanding
    FROM financial_schema.recovery_obligations
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE
      AND status IN ('OUTSTANDING', 'PARTIALLY_RECOVERED');

    SELECT
      COALESCE(SUM(CASE WHEN status IN ('RECEIVED', 'UNDER_REVIEW') THEN amount ELSE 0 END), 0),
      COALESCE(SUM(CASE WHEN ledger_transaction_reference IS NOT NULL THEN amount ELSE 0 END), 0)
    INTO v_chargeback_open, v_chargeback_accepted
    FROM financial_schema.chargeback_cases
    WHERE escrow_id = p_escrow_id
      AND is_deleted = FALSE;

    v_held := v_funding
      - v_executed_settlements
      - v_reserved_settlements
      - v_confirmed_refunds_funded
      - v_reserved_refunds_funded
      - v_chargeback_open
      - v_chargeback_accepted;

    v_refundable := v_funding
      - v_confirmed_refunds_total
      - v_reserved_refunds_total
      - v_chargeback_open
      - v_chargeback_accepted;

    v_settleable := v_held;

    RETURN jsonb_build_object(
      'escrow_id', p_escrow_id::text,
      'currency', v_escrow.currency,
      'escrow_amount', v_escrow.amount,
      'confirmed_funding', v_funding,
      'intent_total', v_intent_total,
      'overfunding_amount', v_overfunding,
      'funding_exceeds_escrow', v_overfunding > 0,
      'confirmed_settlements', v_executed_settlements,
      'reserved_settlements', v_reserved_settlements,
      'confirmed_refunds_total', v_confirmed_refunds_total,
      'confirmed_refunds_funded', v_confirmed_refunds_funded,
      'reserved_refunds_total', v_reserved_refunds_total,
      'reserved_refunds_funded', v_reserved_refunds_funded,
      'recovery_outstanding', v_recovery_outstanding,
      'chargeback_open', v_chargeback_open,
      'chargeback_accepted', v_chargeback_accepted,
      'held_balance', v_held,
      'refundable_balance', v_refundable,
      'settleable_balance', v_settleable
    );
END;
$fn$;

REVOKE ALL ON FUNCTION public.escrow_financial_position(UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.escrow_financial_position(UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.escrow_financial_position(UUID, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.escrow_financial_position(UUID, UUID) TO service_role;

COMMENT ON FUNCTION public.escrow_financial_position(UUID, UUID) IS
  'I-7 WS2: authoritative escrow-level conservation calculation. Confirmed funding is historical (CONFIRMED or REFUNDED intents) so D7 refund status changes cannot erase received funding.';
DO $ws2_overfunding_post$
DECLARE
  v_def TEXT;
BEGIN
  SELECT pg_get_functiondef(p.oid) INTO v_def
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'escrow_financial_position';
  IF v_def IS NULL
     OR v_def NOT LIKE '%overfunding_amount%'
     OR v_def NOT LIKE '%funding_exceeds_escrow%'
     OR v_def NOT LIKE '%''CONFIRMED'', ''REFUNDED''%' THEN
    RAISE EXCEPTION '103 POST: escrow_financial_position lacks overfunding reporting or historical funding';
  END IF;
  IF has_function_privilege('authenticated', 'public.escrow_financial_position(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.escrow_financial_position(uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '103 POST: escrow_financial_position is executable by a client role';
  END IF;
END
$ws2_overfunding_post$;

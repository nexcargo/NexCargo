-- NexCargo I-7.1 — Payment database restoration: escrow detail read repair
--
-- Forward-only follow-up to 082. PostgreSQL rejects the 082
-- get_escrow_with_details() body at runtime with
--   column "payment_intents" does not exist
-- because the two aggregate CTEs were referenced as bare identifiers inside
-- scalar subqueries. 082 is retained in history; this migration replaces only
-- get_escrow_with_details() with the corrected body and re-asserts its grants.
--
-- Scope: exactly one function. No table, RLS, audit, ledger or settlement
-- change. SECURITY DEFINER + pinned search_path are preserved.
-- ============================================================================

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

-- Post-state: the repaired function exists, is SECDEF with a pinned search_path,
-- and retains authenticated-only execution.
DO $i7_fix$
BEGIN
    IF to_regprocedure('public.get_escrow_with_details(uuid)') IS NULL THEN
        RAISE EXCEPTION '083 POST: get_escrow_with_details is absent';
    END IF;
    IF NOT (SELECT prosecdef FROM pg_proc
            WHERE oid = 'public.get_escrow_with_details(uuid)'::regprocedure) THEN
        RAISE EXCEPTION '083 POST: get_escrow_with_details is not SECURITY DEFINER';
    END IF;
    IF NOT (SELECT proconfig @> ARRAY['search_path=pg_catalog, public']
            FROM pg_proc WHERE oid = 'public.get_escrow_with_details(uuid)'::regprocedure) THEN
        RAISE EXCEPTION '083 POST: get_escrow_with_details lost the pinned search_path';
    END IF;
    IF has_function_privilege('anon','public.get_escrow_with_details(uuid)','EXECUTE')
       OR has_function_privilege('service_role','public.get_escrow_with_details(uuid)','EXECUTE')
       OR NOT has_function_privilege('authenticated','public.get_escrow_with_details(uuid)','EXECUTE') THEN
        RAISE EXCEPTION '083 POST: get_escrow_with_details grants are not the intended set';
    END IF;
END
$i7_fix$;

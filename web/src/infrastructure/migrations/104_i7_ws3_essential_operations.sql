-- ============================================================================
-- NexCargo Migration 104 - I-7 Workstream 3 Essential Financial Operations
--
-- Authority: LA authorization for I-7 Workstream 3 (development environment only).
--
-- PURPOSE
--   Add the minimum durable state needed to operate the existing financial
--   instruments without changing accepted W1/W2 accounting decisions:
--     1. Settlement submission tracking (attempts, lease, retry visibility).
--     2. Reconciliation exceptions persisted for investigation.
--     3. Service-role-only claim/record RPCs for a small controlled processor.
--
-- DESIGN NOTES
--   * Reuses settlement_requests and refund_outbound_instructions. No second
--     queue, event store or state machine is introduced.
--   * Settlement approval_status semantics are unchanged: only
--     confirm_settlement_via_webhook() may set EXECUTED.
--   * Refund submission continues to use submit_refund_execution().
--   * Reconciliation exceptions are advisory operational records; they never
--     move funds or change escrow/ledger state.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- SECTION 1: Settlement submission tracking
-- ----------------------------------------------------------------------------
ALTER TABLE financial_schema.settlement_requests
  ADD COLUMN IF NOT EXISTS submission_status VARCHAR(20) NOT NULL DEFAULT 'PENDING',
  ADD COLUMN IF NOT EXISTS submission_attempts INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS max_submission_attempts INTEGER NOT NULL DEFAULT 5,
  ADD COLUMN IF NOT EXISTS next_submission_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS claimed_by VARCHAR(100),
  ADD COLUMN IF NOT EXISTS claimed_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS last_submission_error TEXT,
  ADD COLUMN IF NOT EXISTS provider_submission_reference VARCHAR(255);

DO $m104_settlement_constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'settlement_requests_submission_status_check'
      AND conrelid = 'financial_schema.settlement_requests'::regclass
  ) THEN
    ALTER TABLE financial_schema.settlement_requests
      ADD CONSTRAINT settlement_requests_submission_status_check
      CHECK (submission_status IN ('PENDING', 'SUBMITTED', 'FAILED', 'EXHAUSTED'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'settlement_requests_submission_attempts_check'
      AND conrelid = 'financial_schema.settlement_requests'::regclass
  ) THEN
    ALTER TABLE financial_schema.settlement_requests
      ADD CONSTRAINT settlement_requests_submission_attempts_check
      CHECK (submission_attempts >= 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'settlement_requests_max_submission_attempts_check'
      AND conrelid = 'financial_schema.settlement_requests'::regclass
  ) THEN
    ALTER TABLE financial_schema.settlement_requests
      ADD CONSTRAINT settlement_requests_max_submission_attempts_check
      CHECK (max_submission_attempts BETWEEN 1 AND 20);
  END IF;
END
$m104_settlement_constraints$;

CREATE INDEX IF NOT EXISTS idx_settlement_requests_submission_claimable
  ON financial_schema.settlement_requests (submission_status, next_submission_at)
  WHERE is_deleted = FALSE AND approval_status = 'APPROVED';

COMMENT ON COLUMN financial_schema.settlement_requests.submission_status IS
  'I-7 WS3: internal submission state. SUBMITTED/EXHAUSTED never mean funds moved; only provider confirmation sets EXECUTED.';
COMMENT ON COLUMN financial_schema.settlement_requests.provider_submission_reference IS
  'I-7 WS3: reference returned by the trusted submission adapter. It does not replace bank_execution_reference, which is the provider confirmation binding.';

-- ----------------------------------------------------------------------------
-- SECTION 2: Reconciliation exceptions
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS financial_schema.reconciliation_exceptions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  escrow_id UUID NOT NULL REFERENCES financial_schema.escrow_records(id),
  exception_type VARCHAR(50) NOT NULL,
  severity VARCHAR(10) NOT NULL DEFAULT 'HIGH',
  status VARCHAR(20) NOT NULL DEFAULT 'OPEN',
  fingerprint VARCHAR(200) NOT NULL,
  details JSONB NOT NULL DEFAULT '{}'::jsonb,
  detected_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_detected_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  resolved_at TIMESTAMPTZ,
  resolved_by UUID REFERENCES auth.users(id),
  resolution_note TEXT,
  correlation_id UUID,
  version INTEGER NOT NULL DEFAULT 1,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT reconciliation_exceptions_type_check CHECK (
    exception_type IN (
      'UNRECORDED_PAYMENT',
      'UNCONFIRMED_LEDGER_ENTRY',
      'AMOUNT_DISCREPANCY',
      'SETTLEMENT_MISMATCH',
      'REFUND_MISMATCH',
      'RECOVERY_MISMATCH',
      'CHARGEBACK_MISMATCH',
      'FUNDING_OVERFUNDED',
      'CONSERVATION_MISMATCH',
      'MISSING_CONFIRMATION'
    )
  ),
  CONSTRAINT reconciliation_exceptions_severity_check
    CHECK (severity IN ('LOW', 'MEDIUM', 'HIGH', 'CRITICAL')),
  CONSTRAINT reconciliation_exceptions_status_check
    CHECK (status IN ('OPEN', 'RESOLVED', 'IGNORED')),
  CONSTRAINT reconciliation_exceptions_details_size_check
    CHECK (octet_length(details::text) <= 16384),
  CONSTRAINT reconciliation_exceptions_fingerprint_check
    CHECK (btrim(fingerprint) <> '' AND length(fingerprint) <= 200)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_reconciliation_exceptions_open_fingerprint
  ON financial_schema.reconciliation_exceptions (escrow_id, exception_type, fingerprint)
  WHERE is_deleted = FALSE AND status = 'OPEN';

CREATE INDEX IF NOT EXISTS idx_reconciliation_exceptions_status
  ON financial_schema.reconciliation_exceptions (status, severity, detected_at DESC);

CREATE INDEX IF NOT EXISTS idx_reconciliation_exceptions_escrow
  ON financial_schema.reconciliation_exceptions (escrow_id);

ALTER TABLE financial_schema.reconciliation_exceptions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS reconciliation_exceptions_read ON financial_schema.reconciliation_exceptions;
CREATE POLICY reconciliation_exceptions_read ON financial_schema.reconciliation_exceptions
  FOR SELECT TO authenticated
  USING (public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN'));

GRANT SELECT ON financial_schema.reconciliation_exceptions TO authenticated;

DROP TRIGGER IF EXISTS trg_reconciliation_exceptions_financial_audit
  ON financial_schema.reconciliation_exceptions;
CREATE TRIGGER trg_reconciliation_exceptions_financial_audit
  AFTER INSERT OR UPDATE OR DELETE ON financial_schema.reconciliation_exceptions
  FOR EACH ROW EXECUTE FUNCTION financial_schema.audit_financial_change();

COMMENT ON TABLE financial_schema.reconciliation_exceptions IS
  'I-7 WS3: persisted reconciliation mismatch or missing-confirmation evidence. Advisory only; never changes escrow, settlement, refund, chargeback or ledger state.';

-- ----------------------------------------------------------------------------
-- SECTION 3: Service-role-only claim RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_pending_refund_submissions(
    p_limit INTEGER DEFAULT 10,
    p_worker TEXT DEFAULT 'financial-processor',
    p_lease_seconds INTEGER DEFAULT 300
)
RETURNS SETOF financial_schema.refund_outbound_instructions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: refund submission claims require service_role';
    END IF;
    IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
        RAISE EXCEPTION 'INVALID_LIMIT: limit must be 1..50';
    END IF;
    IF p_lease_seconds IS NULL OR p_lease_seconds < 30 OR p_lease_seconds > 3600 THEN
        RAISE EXCEPTION 'INVALID_LEASE: lease must be 30..3600 seconds';
    END IF;

    RETURN QUERY
    WITH candidates AS (
        SELECT i.id
        FROM financial_schema.refund_outbound_instructions i
        WHERE i.is_deleted = FALSE
          AND i.status = 'PREPARED'
          AND i.attempts < i.max_attempts
          AND i.next_attempt_at <= now()
          AND (i.claimed_at IS NULL OR i.claimed_at < now() - make_interval(secs => p_lease_seconds))
        ORDER BY i.next_attempt_at, i.created_at
        LIMIT p_limit
        FOR UPDATE SKIP LOCKED
    )
    UPDATE financial_schema.refund_outbound_instructions i
    SET claimed_by = left(COALESCE(NULLIF(btrim(p_worker), ''), 'financial-processor'), 100),
        claimed_at = now(),
        updated_at = now(),
        version = i.version + 1
    FROM candidates c
    WHERE i.id = c.id
    RETURNING i.*;
END;
$function$;

REVOKE ALL ON FUNCTION public.claim_pending_refund_submissions(INTEGER, TEXT, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_pending_refund_submissions(INTEGER, TEXT, INTEGER) FROM anon;
REVOKE ALL ON FUNCTION public.claim_pending_refund_submissions(INTEGER, TEXT, INTEGER) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.claim_pending_refund_submissions(INTEGER, TEXT, INTEGER) TO service_role;

CREATE OR REPLACE FUNCTION public.claim_pending_settlement_submissions(
    p_limit INTEGER DEFAULT 10,
    p_worker TEXT DEFAULT 'financial-processor',
    p_lease_seconds INTEGER DEFAULT 300
)
RETURNS SETOF financial_schema.settlement_requests
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: settlement submission claims require service_role';
    END IF;
    IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
        RAISE EXCEPTION 'INVALID_LIMIT: limit must be 1..50';
    END IF;
    IF p_lease_seconds IS NULL OR p_lease_seconds < 30 OR p_lease_seconds > 3600 THEN
        RAISE EXCEPTION 'INVALID_LEASE: lease must be 30..3600 seconds';
    END IF;

    RETURN QUERY
    WITH candidates AS (
        SELECT s.id
        FROM financial_schema.settlement_requests s
        WHERE s.is_deleted = FALSE
          AND s.approval_status = 'APPROVED'
          AND s.bank_execution_reference IS NOT NULL
          AND s.submission_status IN ('PENDING', 'FAILED')
          AND s.submission_attempts < s.max_submission_attempts
          AND s.next_submission_at <= now()
          AND (s.claimed_at IS NULL OR s.claimed_at < now() - make_interval(secs => p_lease_seconds))
        ORDER BY s.next_submission_at, s.created_at
        LIMIT p_limit
        FOR UPDATE SKIP LOCKED
    )
    UPDATE financial_schema.settlement_requests s
    SET claimed_by = left(COALESCE(NULLIF(btrim(p_worker), ''), 'financial-processor'), 100),
        claimed_at = now(),
        updated_at = now(),
        version = COALESCE(s.version, 1) + 1
    FROM candidates c
    WHERE s.id = c.id
    RETURNING s.*;
END;
$function$;

REVOKE ALL ON FUNCTION public.claim_pending_settlement_submissions(INTEGER, TEXT, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_pending_settlement_submissions(INTEGER, TEXT, INTEGER) FROM anon;
REVOKE ALL ON FUNCTION public.claim_pending_settlement_submissions(INTEGER, TEXT, INTEGER) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.claim_pending_settlement_submissions(INTEGER, TEXT, INTEGER) TO service_role;

-- ----------------------------------------------------------------------------
-- SECTION 4: Settlement submission recording
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.record_settlement_submission(
    p_settlement_id UUID,
    p_status VARCHAR,
    p_provider_submission_reference VARCHAR DEFAULT NULL,
    p_error TEXT DEFAULT NULL,
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_settlement financial_schema.settlement_requests%ROWTYPE;
    v_status VARCHAR;
    v_attempts INTEGER;
    v_next TIMESTAMPTZ;
BEGIN
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: settlement submission recording requires service_role';
    END IF;

    v_status := UPPER(COALESCE(p_status, ''));
    IF v_status NOT IN ('SUBMITTED', 'FAILED') THEN
        RAISE EXCEPTION 'INVALID_SUBMISSION_STATUS: % is not a valid settlement submission status', p_status;
    END IF;
    IF p_provider_submission_reference IS NOT NULL
       AND length(p_provider_submission_reference) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_SUBMISSION_REFERENCE: reference exceeds 255 characters';
    END IF;

    SELECT * INTO v_settlement
    FROM financial_schema.settlement_requests
    WHERE id = p_settlement_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_settlement.id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_FOUND: settlement % not found', p_settlement_id;
    END IF;
    IF v_settlement.approval_status = 'EXECUTED' THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'settlement_already_executed',
            'settlement_id', v_settlement.id::text,
            'approval_status', 'EXECUTED',
            'funds_moved', TRUE,
            'message', 'Settlement is already externally confirmed; no submission state changed.'
        );
    END IF;
    IF v_settlement.approval_status <> 'APPROVED' OR v_settlement.bank_execution_reference IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT_NOT_INSTRUCTED: settlement % is %, instruction reference %',
            p_settlement_id, v_settlement.approval_status, COALESCE(v_settlement.bank_execution_reference, 'NULL');
    END IF;

    v_attempts := v_settlement.submission_attempts + 1;

    IF v_status = 'SUBMITTED' THEN
        UPDATE financial_schema.settlement_requests
        SET submission_status = 'SUBMITTED',
            submission_attempts = v_attempts,
            provider_submission_reference = COALESCE(p_provider_submission_reference, provider_submission_reference),
            last_submission_error = NULL,
            claimed_by = NULL,
            claimed_at = NULL,
            updated_at = now(),
            version = COALESCE(version, 1) + 1,
            correlation_id = COALESCE(p_correlation_id, correlation_id)
        WHERE id = p_settlement_id;

        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'settlement_submission_recorded',
            'settlement_id', p_settlement_id::text,
            'approval_status', 'APPROVED',
            'submission_status', 'SUBMITTED',
            'submission_attempts', v_attempts,
            'provider_submission_reference', COALESCE(p_provider_submission_reference, v_settlement.provider_submission_reference),
            'funds_moved', FALSE,
            'external_execution', 'SUBMITTED_TO_PROVIDER',
            'message', 'Settlement instruction submitted for execution. Awaiting authoritative provider confirmation.'
        );
    END IF;

    v_next := now() + make_interval(mins => LEAST(60, GREATEST(1, v_attempts * 5)));

    UPDATE financial_schema.settlement_requests
    SET submission_status = CASE WHEN v_attempts >= max_submission_attempts THEN 'EXHAUSTED' ELSE 'FAILED' END,
        submission_attempts = v_attempts,
        last_submission_error = left(COALESCE(p_error, 'unknown submission failure'), 500),
        failure_reason = left(COALESCE(p_error, 'unknown submission failure'), 500),
        next_submission_at = v_next,
        claimed_by = NULL,
        claimed_at = NULL,
        updated_at = now(),
        version = COALESCE(version, 1) + 1,
        correlation_id = COALESCE(p_correlation_id, correlation_id)
    WHERE id = p_settlement_id;

    RETURN jsonb_build_object(
        'success', FALSE,
        'action', 'settlement_submission_failed',
        'settlement_id', p_settlement_id::text,
        'approval_status', 'APPROVED',
        'submission_status', CASE WHEN v_attempts >= v_settlement.max_submission_attempts THEN 'EXHAUSTED' ELSE 'FAILED' END,
        'submission_attempts', v_attempts,
        'next_submission_at', v_next,
        'funds_moved', FALSE,
        'external_execution', 'NOT_CONFIRMED',
        'message', 'Settlement submission failed. Approval status is unchanged; no funds moved.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.record_settlement_submission(UUID, VARCHAR, VARCHAR, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_settlement_submission(UUID, VARCHAR, VARCHAR, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.record_settlement_submission(UUID, VARCHAR, VARCHAR, TEXT, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.record_settlement_submission(UUID, VARCHAR, VARCHAR, TEXT, UUID) TO service_role;

-- ----------------------------------------------------------------------------
-- SECTION 5: Reconciliation exception recording/resolution
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.record_reconciliation_exception(
    p_escrow_id UUID,
    p_exception_type VARCHAR,
    p_fingerprint VARCHAR,
    p_details JSONB DEFAULT '{}'::jsonb,
    p_severity VARCHAR DEFAULT 'HIGH',
    p_correlation_id UUID DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_existing financial_schema.reconciliation_exceptions%ROWTYPE;
    v_type VARCHAR;
    v_severity VARCHAR;
BEGIN
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: reconciliation exception recording requires service_role';
    END IF;

    v_type := UPPER(COALESCE(p_exception_type, ''));
    IF v_type NOT IN (
        'UNRECORDED_PAYMENT', 'UNCONFIRMED_LEDGER_ENTRY', 'AMOUNT_DISCREPANCY',
        'SETTLEMENT_MISMATCH', 'REFUND_MISMATCH', 'RECOVERY_MISMATCH',
        'CHARGEBACK_MISMATCH', 'FUNDING_OVERFUNDED', 'CONSERVATION_MISMATCH',
        'MISSING_CONFIRMATION'
    ) THEN
        RAISE EXCEPTION 'INVALID_EXCEPTION_TYPE: % is not supported', p_exception_type;
    END IF;
    IF p_fingerprint IS NULL OR btrim(p_fingerprint) = '' OR length(p_fingerprint) > 200 THEN
        RAISE EXCEPTION 'INVALID_FINGERPRINT: fingerprint must be 1..200 characters';
    END IF;
    IF p_details IS NOT NULL AND octet_length(p_details::text) > 16384 THEN
        RAISE EXCEPTION 'INVALID_DETAILS: details exceed 16KB';
    END IF;

    v_severity := UPPER(COALESCE(p_severity, 'HIGH'));
    IF v_severity NOT IN ('LOW', 'MEDIUM', 'HIGH', 'CRITICAL') THEN
        v_severity := 'HIGH';
    END IF;

    SELECT * INTO v_existing
    FROM financial_schema.reconciliation_exceptions
    WHERE escrow_id = p_escrow_id
      AND exception_type = v_type
      AND fingerprint = btrim(p_fingerprint)
      AND status = 'OPEN'
      AND is_deleted = FALSE
    FOR UPDATE;

    IF v_existing.id IS NOT NULL THEN
        UPDATE financial_schema.reconciliation_exceptions
        SET details = COALESCE(p_details, details),
            severity = v_severity,
            last_detected_at = now(),
            updated_at = now(),
            version = v_existing.version + 1,
            correlation_id = COALESCE(p_correlation_id, correlation_id)
        WHERE id = v_existing.id;

        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'reconciliation_exception_refreshed',
            'exception_id', v_existing.id::text,
            'exception_type', v_type,
            'status', 'OPEN'
        );
    END IF;

    INSERT INTO financial_schema.reconciliation_exceptions (
        escrow_id, exception_type, severity, fingerprint, details, correlation_id
    ) VALUES (
        p_escrow_id, v_type, v_severity, btrim(p_fingerprint), COALESCE(p_details, '{}'::jsonb), p_correlation_id
    )
    RETURNING id INTO v_existing.id;

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'reconciliation_exception_recorded',
        'exception_id', v_existing.id::text,
        'exception_type', v_type,
        'status', 'OPEN'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.record_reconciliation_exception(UUID, VARCHAR, VARCHAR, JSONB, VARCHAR, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_reconciliation_exception(UUID, VARCHAR, VARCHAR, JSONB, VARCHAR, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.record_reconciliation_exception(UUID, VARCHAR, VARCHAR, JSONB, VARCHAR, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.record_reconciliation_exception(UUID, VARCHAR, VARCHAR, JSONB, VARCHAR, UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.resolve_reconciliation_exception(
    p_exception_id UUID,
    p_resolution_note TEXT,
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
    v_exception financial_schema.reconciliation_exceptions%ROWTYPE;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;
    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may resolve a reconciliation exception';
    END IF;
    IF p_resolution_note IS NULL OR btrim(p_resolution_note) = '' THEN
        RAISE EXCEPTION 'RESOLUTION_NOTE_REQUIRED: a resolution note is required';
    END IF;

    SELECT * INTO v_exception
    FROM financial_schema.reconciliation_exceptions
    WHERE id = p_exception_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_exception.id IS NULL THEN
        RAISE EXCEPTION 'RECONCILIATION_EXCEPTION_NOT_FOUND: exception % not found', p_exception_id;
    END IF;
    IF v_exception.status <> 'OPEN' THEN
        RAISE EXCEPTION 'RECONCILIATION_EXCEPTION_NOT_OPEN: exception % is %', p_exception_id, v_exception.status;
    END IF;

    UPDATE financial_schema.reconciliation_exceptions
    SET status = 'RESOLVED',
        resolved_at = now(),
        resolved_by = v_caller,
        resolution_note = left(p_resolution_note, 2000),
        updated_at = now(),
        version = v_exception.version + 1,
        correlation_id = COALESCE(p_correlation_id, correlation_id)
    WHERE id = p_exception_id;

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'reconciliation_exception_resolved',
        'exception_id', p_exception_id::text,
        'status', 'RESOLVED',
        'funds_moved', FALSE
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.resolve_reconciliation_exception(UUID, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.resolve_reconciliation_exception(UUID, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.resolve_reconciliation_exception(UUID, TEXT, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.resolve_reconciliation_exception(UUID, TEXT, UUID) TO authenticated;

-- ----------------------------------------------------------------------------
-- SECTION 6: Post-change assertions
-- ----------------------------------------------------------------------------
DO $m104_post$
DECLARE
  v_missing TEXT := '';
BEGIN
  IF to_regclass('financial_schema.reconciliation_exceptions') IS NULL THEN
    v_missing := v_missing || 'reconciliation_exceptions;';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'financial_schema'
      AND table_name = 'settlement_requests'
      AND column_name = 'submission_status'
  ) THEN
    v_missing := v_missing || 'settlement submission_status;';
  END IF;
  IF NOT has_function_privilege(
    'service_role',
    'public.claim_pending_refund_submissions(integer,text,integer)',
    'EXECUTE'
  ) THEN
    v_missing := v_missing || 'claim_pending_refund_submissions;';
  END IF;
  IF NOT has_function_privilege(
    'service_role',
    'public.claim_pending_settlement_submissions(integer,text,integer)',
    'EXECUTE'
  ) THEN
    v_missing := v_missing || 'claim_pending_settlement_submissions;';
  END IF;
  IF has_function_privilege(
    'authenticated',
    'public.record_settlement_submission(uuid,character varying,character varying,text,uuid)',
    'EXECUTE'
  ) THEN
    v_missing := v_missing || 'record_settlement_submission leaked to authenticated;';
  END IF;

  IF v_missing <> '' THEN
    RAISE EXCEPTION '104 POST: %', v_missing;
  END IF;
END
$m104_post$;

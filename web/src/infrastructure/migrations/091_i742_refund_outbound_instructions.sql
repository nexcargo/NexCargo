-- ============================================================================
-- NexCargo Migration 091 - I-7.4.2 Refund External Execution Infrastructure
--
-- Scope (LA-authorized, I-7.4.2):
--   1. Dedicated financial_schema.refund_outbound_instructions table for durable
--      outbound refund instruction tracking (PREPARED / SUBMITTED / ACCEPTED /
--      CONFIRMED / FAILED / REJECTED).
--   2. prepare_refund_instruction() RPC: idempotent, concurrency-safe preparation.
--      Refund status stays AUTHORIZED; outbound instruction becomes PREPARED.
--   3. submit_refund_execution() RPC: service_role-only status transition after
--      provider submission. PREPARED/SUBMITTED -> SUBMITTED/ACCEPTED/FAILED.
--      ACCEPTED moves refund_instructions to AWAITING_EXTERNAL_CONFIRMATION.
--
-- Not implemented here: confirm_refund_via_webhook() (migration 092), provider
-- adapter activation, ledger entries (accounting decisions deferred to LA).
--
-- Governing authority:
--   PROMPT 0 v1.3 PERMISSION RULES: Moderators investigate only; no financial
--     edits. Only ADMIN/SUPER_ADMIN exercise financial authority.
--   ESS-001F: NexCargo never custodies or executes customer funds.
--   Decision 1: Dedicated outbound table; do NOT reuse provider_webhook_events.
--   Decision 3: Preparation leaves refund_instructions.status = AUTHORIZED.
--
-- ROLLBACK (forward-only file; only with LA authorization):
--   DROP FUNCTION public.submit_refund_execution(...);
--   DROP FUNCTION public.prepare_refund_instruction(...);
--   DROP TRIGGER trg_refund_outbound_instructions_financial_audit ON
--     financial_schema.refund_outbound_instructions;
--   DROP TABLE financial_schema.refund_outbound_instructions;
--   DELETE FROM supabase_migrations.schema_migrations
--     WHERE name = '091_i742_refund_outbound_instructions';
-- ============================================================================

DO $i742_pre$
BEGIN
  IF to_regclass('financial_schema.refund_instructions') IS NULL THEN
    RAISE EXCEPTION '091 PRE: financial_schema.refund_instructions is absent';
  END IF;
  IF to_regclass('financial_schema.provider_webhook_events') IS NULL THEN
    RAISE EXCEPTION '091 PRE: financial_schema.provider_webhook_events is absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'effective_user_role'
  ) THEN
    RAISE EXCEPTION '091 PRE: public.effective_user_role() is absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'audit_financial_change'
  ) THEN
    RAISE EXCEPTION '091 PRE: financial_schema.audit_financial_change() is absent';
  END IF;
  IF to_regclass('financial_schema.refund_outbound_instructions') IS NOT NULL THEN
    RAISE EXCEPTION '091 PRE: financial_schema.refund_outbound_instructions already exists';
  END IF;
END
$i742_pre$;

CREATE TABLE financial_schema.refund_outbound_instructions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  refund_id UUID NOT NULL REFERENCES financial_schema.refund_instructions(id),
  instruction_reference VARCHAR(64) NOT NULL UNIQUE,
  provider VARCHAR(50) NOT NULL CHECK (btrim(provider) <> ''),
  provider_submission_reference VARCHAR(255),
  provider_execution_reference VARCHAR(255),
  status VARCHAR(20) NOT NULL DEFAULT 'PREPARED'
    CHECK (status IN ('PREPARED', 'SUBMITTED', 'ACCEPTED', 'CONFIRMED', 'FAILED', 'REJECTED')),
  attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  max_attempts INTEGER NOT NULL DEFAULT 5 CHECK (max_attempts BETWEEN 1 AND 20),
  next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  claimed_by VARCHAR(100),
  claimed_at TIMESTAMPTZ,
  last_error TEXT,
  payload JSONB NOT NULL DEFAULT '{}'::jsonb,
  correlation_id UUID,
  version INTEGER NOT NULL DEFAULT 1,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- One active outbound instruction per refund (PREPARED/SUBMITTED/ACCEPTED).
CREATE UNIQUE INDEX idx_refund_outbound_instructions_one_active_per_refund
  ON financial_schema.refund_outbound_instructions (refund_id)
  WHERE is_deleted = FALSE AND status IN ('PREPARED', 'SUBMITTED', 'ACCEPTED');

-- Provider submission reference dedup (prevents duplicate execution).
CREATE UNIQUE INDEX idx_refund_outbound_instructions_provider_submission_ref
  ON financial_schema.refund_outbound_instructions (provider, provider_submission_reference)
  WHERE provider_submission_reference IS NOT NULL;

-- Provider execution reference dedup.
CREATE UNIQUE INDEX idx_refund_outbound_instructions_provider_execution_ref
  ON financial_schema.refund_outbound_instructions (provider, provider_execution_reference)
  WHERE provider_execution_reference IS NOT NULL;

CREATE INDEX idx_refund_outbound_instructions_refund_id
  ON financial_schema.refund_outbound_instructions(refund_id);
CREATE INDEX idx_refund_outbound_instructions_status
  ON financial_schema.refund_outbound_instructions(status);
CREATE INDEX idx_refund_outbound_instructions_claimable
  ON financial_schema.refund_outbound_instructions (status, next_attempt_at)
  WHERE status IN ('PREPARED', 'SUBMITTED', 'FAILED');

ALTER TABLE financial_schema.refund_outbound_instructions
  ADD CONSTRAINT refund_outbound_instructions_payload_size_check
  CHECK (octet_length(payload::text) <= 16384);

COMMENT ON TABLE financial_schema.refund_outbound_instructions IS
  'I-7.4.2: durable outbound refund instruction. Preparation (PREPARED) does not move refund_instructions out of AUTHORIZED. Only verified provider acceptance moves to ACCEPTED; only authenticated external confirmation moves to CONFIRMED. No ledger entries are created here; accounting treatment deferred pending LA decision.';

ALTER TABLE financial_schema.refund_outbound_instructions ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE financial_schema.refund_outbound_instructions FROM PUBLIC;
REVOKE ALL ON TABLE financial_schema.refund_outbound_instructions FROM anon;
REVOKE ALL ON TABLE financial_schema.refund_outbound_instructions FROM authenticated;
REVOKE ALL ON TABLE financial_schema.refund_outbound_instructions FROM service_role;

CREATE TRIGGER trg_refund_outbound_instructions_financial_audit
  AFTER INSERT OR UPDATE OR DELETE ON financial_schema.refund_outbound_instructions
  FOR EACH ROW EXECUTE FUNCTION financial_schema.audit_financial_change();

CREATE OR REPLACE FUNCTION public.prepare_refund_instruction(
    p_refund_id UUID,
    p_provider VARCHAR,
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
    v_existing financial_schema.refund_outbound_instructions%ROWTYPE;
    v_id UUID;
    v_instruction_ref TEXT;
BEGIN
    v_caller := auth.uid();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: no authenticated user';
    END IF;

    v_role := COALESCE(public.effective_user_role(), '');
    IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
        RAISE EXCEPTION 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may prepare a refund instruction';
    END IF;

    IF p_provider IS NULL OR btrim(p_provider) = '' OR length(p_provider) > 50 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER: provider must be 1..50 characters';
    END IF;

    SELECT * INTO v_refund
    FROM financial_schema.refund_instructions
    WHERE id = p_refund_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_refund.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_NOT_FOUND: refund % not found', p_refund_id;
    END IF;

    IF v_refund.status <> 'AUTHORIZED' THEN
        RAISE EXCEPTION 'INVALID_REFUND_STATUS: refund % is in status %, must be AUTHORIZED to prepare', p_refund_id, v_refund.status;
    END IF;

    -- Idempotent: return existing active instruction if present.
    SELECT * INTO v_existing
    FROM financial_schema.refund_outbound_instructions
    WHERE refund_id = p_refund_id
      AND is_deleted = FALSE
      AND status IN ('PREPARED', 'SUBMITTED', 'ACCEPTED')
    FOR UPDATE;

    IF v_existing.id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'refund_instruction_exists',
            'instruction_id', v_existing.id::text,
            'instruction_reference', v_existing.instruction_reference,
            'refund_id', p_refund_id::text,
            'status', v_existing.status,
            'provider', v_existing.provider,
            'funds_moved', FALSE,
            'message', 'Refund instruction already exists for this refund.'
        );
    END IF;

    v_id := gen_random_uuid();
    v_instruction_ref := 'RFDI-' || v_id::text;

    INSERT INTO financial_schema.refund_outbound_instructions (
        id, refund_id, instruction_reference, provider, status,
        attempts, max_attempts, next_attempt_at, correlation_id, version, is_deleted
    ) VALUES (
        v_id, p_refund_id, v_instruction_ref, p_provider, 'PREPARED',
        0, 5, now(), p_correlation_id, 1, FALSE
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'action', 'refund_instruction_prepared',
        'instruction_id', v_id::text,
        'instruction_reference', v_instruction_ref,
        'refund_id', p_refund_id::text,
        'status', 'PREPARED',
        'provider', p_provider,
        'funds_moved', FALSE,
        'external_execution', 'NOT_SUBMITTED',
        'message', 'Refund instruction prepared. It requires service-role submission before external execution.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) FROM service_role;
GRANT EXECUTE ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) TO authenticated;

COMMENT ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) IS
  'I-7.4.2: prepares a refund outbound instruction. Refund status stays AUTHORIZED; outbound instruction becomes PREPARED. No funds moved. Idempotent.';

CREATE OR REPLACE FUNCTION public.submit_refund_execution(
    p_instruction_id UUID,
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
    v_instruction financial_schema.refund_outbound_instructions%ROWTYPE;
    v_refund financial_schema.refund_instructions%ROWTYPE;
    v_status VARCHAR;
BEGIN
    -- service_role only: submission boundary is trusted worker context.
    IF COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'UNAUTHORIZED: refund submission requires the trusted service_role context';
    END IF;

    v_status := UPPER(COALESCE(p_status, ''));
    IF v_status NOT IN ('SUBMITTED', 'ACCEPTED', 'FAILED', 'REJECTED') THEN
        RAISE EXCEPTION 'INVALID_SUBMISSION_STATUS: % is not a valid submission status', p_status;
    END IF;

    IF p_provider_submission_reference IS NOT NULL
       AND length(p_provider_submission_reference) > 255 THEN
        RAISE EXCEPTION 'INVALID_PROVIDER_SUBMISSION_REFERENCE: provider submission reference exceeds 255 characters';
    END IF;

    SELECT * INTO v_instruction
    FROM financial_schema.refund_outbound_instructions
    WHERE id = p_instruction_id AND is_deleted = FALSE
    FOR UPDATE;

    IF v_instruction.id IS NULL THEN
        RAISE EXCEPTION 'REFUND_INSTRUCTION_NOT_FOUND: refund instruction % not found', p_instruction_id;
    END IF;

    IF v_instruction.status <> 'PREPARED' AND v_instruction.status <> 'SUBMITTED' THEN
        RAISE EXCEPTION 'INVALID_INSTRUCTION_STATUS: refund instruction % is in status %, cannot transition from PREPARED/SUBMITTED', p_instruction_id, v_instruction.status;
    END IF;

    UPDATE financial_schema.refund_outbound_instructions
    SET status = v_status,
        provider_submission_reference = COALESCE(p_provider_submission_reference, v_instruction.provider_submission_reference),
        attempts = v_instruction.attempts + 1,
        next_attempt_at = now(),
        updated_at = now(),
        version = version + 1,
        correlation_id = COALESCE(p_correlation_id, correlation_id),
        last_error = CASE WHEN v_status = 'FAILED' THEN left(p_error, 500) ELSE v_instruction.last_error END
    WHERE id = p_instruction_id AND is_deleted = FALSE;

    IF v_status = 'ACCEPTED' THEN
        SELECT * INTO v_refund
        FROM financial_schema.refund_instructions
        WHERE id = v_instruction.refund_id AND is_deleted = FALSE
        FOR UPDATE;

        IF v_refund.id IS NULL THEN
            RAISE EXCEPTION 'REFUND_NOT_FOUND: refund % not found', v_instruction.refund_id;
        END IF;

        UPDATE financial_schema.refund_instructions
        SET status = 'AWAITING_EXTERNAL_CONFIRMATION',
            updated_at = now(),
            version = COALESCE(version, 1) + 1
        WHERE id = v_instruction.refund_id AND is_deleted = FALSE;

        RETURN jsonb_build_object(
            'success', TRUE,
            'action', 'refund_instruction_accepted',
            'instruction_id', p_instruction_id::text,
            'instruction_reference', v_instruction.instruction_reference,
            'refund_id', v_instruction.refund_id::text,
            'refund_status', 'AWAITING_EXTERNAL_CONFIRMATION',
            'instruction_status', 'ACCEPTED',
            'provider_submission_reference', COALESCE(p_provider_submission_reference, v_instruction.provider_submission_reference),
            'funds_moved', FALSE,
            'external_execution', 'PROVIDER_ACCEPTED',
            'message', 'Provider accepted refund submission. Awaiting external execution confirmation.'
        );
    END IF;

    RETURN jsonb_build_object(
        'success', v_status <> 'FAILED',
        'action', 'refund_instruction_' || lower(v_status),
        'instruction_id', p_instruction_id::text,
        'instruction_reference', v_instruction.instruction_reference,
        'refund_id', v_instruction.refund_id::text,
        'refund_status', 'AUTHORIZED',
        'instruction_status', v_status,
        'provider_submission_reference', COALESCE(p_provider_submission_reference, v_instruction.provider_submission_reference),
        'funds_moved', FALSE,
        'external_execution', 'SUBMITTED_TO_PROVIDER',
        'message', CASE WHEN v_status = 'FAILED' THEN 'Refund submission failed.' ELSE 'Refund instruction status updated.' END
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_refund_execution(UUID, VARCHAR, VARCHAR, TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.submit_refund_execution(UUID, VARCHAR, VARCHAR, TEXT, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.submit_refund_execution(UUID, VARCHAR, VARCHAR, TEXT, UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.submit_refund_execution(UUID, VARCHAR, VARCHAR, TEXT, UUID) TO service_role;

COMMENT ON FUNCTION public.submit_refund_execution(UUID, VARCHAR, VARCHAR, TEXT, UUID) IS
  'I-7.4.2: updates a refund outbound instruction after provider submission. Service-role only. PREPARED -> SUBMITTED/ACCEPTED/FAILED. ACCEPTED moves refund_instructions to AWAITING_EXTERNAL_CONFIRMATION. No funds moved.';

DO $i742_post$
DECLARE
    v_def TEXT;
    v_hash TEXT;
BEGIN
    -- 1. Table, RLS, indexes.
    IF to_regclass('financial_schema.refund_outbound_instructions') IS NULL THEN
        RAISE EXCEPTION '091 POST: financial_schema.refund_outbound_instructions is absent';
    END IF;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'financial_schema.refund_outbound_instructions'::regclass) THEN
        RAISE EXCEPTION '091 POST: RLS is not enabled on refund_outbound_instructions';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_index
        WHERE indrelid = 'financial_schema.refund_outbound_instructions'::regclass
          AND indpred IS NOT NULL
          AND pg_get_expr(indpred, indrelid) LIKE '%PREPARED%'
    ) THEN
        RAISE EXCEPTION '091 POST: unique active-per-refund index is absent';
    END IF;

    -- 2. No direct grants to client roles.
    IF has_table_privilege('authenticated', 'financial_schema.refund_outbound_instructions', 'SELECT')
       OR has_table_privilege('authenticated', 'financial_schema.refund_outbound_instructions', 'INSERT')
       OR has_table_privilege('authenticated', 'financial_schema.refund_outbound_instructions', 'UPDATE')
       OR has_table_privilege('authenticated', 'financial_schema.refund_outbound_instructions', 'DELETE')
       OR has_table_privilege('service_role', 'financial_schema.refund_outbound_instructions', 'SELECT')
       OR has_table_privilege('service_role', 'financial_schema.refund_outbound_instructions', 'INSERT')
       OR has_table_privilege('service_role', 'financial_schema.refund_outbound_instructions', 'UPDATE')
       OR has_table_privilege('service_role', 'financial_schema.refund_outbound_instructions', 'DELETE') THEN
        RAISE EXCEPTION '091 POST: refund_outbound_instructions exposes direct privileges to client/service roles';
    END IF;

    -- 3. RPCs are SECDEF with pinned search_path and correct grants.
    FOR v_existing IN
        SELECT * FROM (VALUES
            ('prepare_refund_instruction', 'uuid,character varying,uuid', 'authenticated'),
            ('submit_refund_execution', 'uuid,character varying,character varying,text,uuid', 'service_role')
        ) AS t(fn_name, signature, expected_grantee)
    LOOP
        SELECT pg_get_functiondef(p.oid) INTO v_def
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = v_existing.fn_name;
        IF v_def IS NULL THEN
            RAISE EXCEPTION '091 POST: % is absent', v_existing.fn_name;
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'public' AND p.proname = v_existing.fn_name
              AND p.prosecdef AND p.proconfig @> ARRAY['search_path=pg_catalog, public']
        ) THEN
            RAISE EXCEPTION '091 POST: % is not SECDEF with a pinned search_path', v_existing.fn_name;
        END IF;
    END LOOP;

    IF NOT has_function_privilege('authenticated', 'public.prepare_refund_instruction(uuid,character varying,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '091 POST: prepare_refund_instruction not executable by authenticated';
    END IF;
    IF has_function_privilege('anon','public.prepare_refund_instruction(uuid,character varying,uuid)','EXECUTE')
       OR has_function_privilege('service_role','public.prepare_refund_instruction(uuid,character varying,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '091 POST: prepare_refund_instruction grants are not the intended set';
    END IF;
    IF NOT has_function_privilege('service_role','public.submit_refund_execution(uuid,character varying,character varying,text,uuid)','EXECUTE') THEN
        RAISE EXCEPTION '091 POST: submit_refund_execution not executable by service_role';
    END IF;

    -- 4. Existing I-6/I-7 protected functions unchanged (hashes).
    -- (These are re-verified by migration 089 postconditions; this migration
    --  does not touch them, but we confirm they remain present.)
    IF to_regprocedure('public.execute_settlement(uuid,uuid)') IS NULL
       OR to_regprocedure('public.confirm_settlement_via_webhook(uuid,varchar,varchar,numeric,varchar,uuid,uuid)') IS NULL THEN
        RAISE EXCEPTION '091 POST: I-7-FIN-01 settlement functions are absent';
    END IF;
END
$i742_post$;

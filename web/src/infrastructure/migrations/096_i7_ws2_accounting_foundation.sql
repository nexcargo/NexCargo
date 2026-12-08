-- ============================================================================
-- NexCargo Migration 096 - I-7 Workstream 2 Accounting Foundation
--
-- Scope (LA-authorized, I-7 WS2):
--   1. Ledger audit/linkage columns (reversal, adjustment reason, evidence type).
--   2. Ledger entry types CHARGEBACK / ADJUSTMENT / RECOVERY.
--   3. Database-enforced per-transaction debit/credit balance (deferred constraint
--      trigger) and append-only immutability for financial columns.
--   4. Refund accounting columns: accounting lifecycle, funded/recovery split,
--      commission reversal, ledger/settlement linkage.
--   5. Settlement authoritative amount (the amount actually instructed), so a
--      FULL settlement cannot diverge from the amount it released.
--   6. Dispute allocation columns for explicit SPLIT_SETTLEMENT amounts.
--   7. Recovery-obligation and recovery-receipt tables (post-settlement refunds).
--   8. Chargeback case table (separate lifecycle, not an ordinary refund).
--
-- The internal ledger is a non-custodial TRANSFER MIRROR, not a chart of accounts.
-- Semantics: DEBIT = value leaves source; CREDIT = value enters destination.
-- Every transaction_reference must contain equal DEBIT and CREDIT totals.
-- The balance trigger is added only after verifying all existing transactions are
-- already balanced (checked live during implementation).
--
-- Not implemented here: policy RPC behaviour (097-099), protected hashes (100).
--
-- ROLLBACK (forward-only file; only with LA authorization):
--   Drop the triggers/functions/tables/columns added below. Never run against an
--   environment that has recorded WS2 accounting entries without first exporting
--   an audit copy.
-- ============================================================================

DO $ws2_foundation_pre$
BEGIN
  IF to_regclass('financial_schema.financial_ledger_entries') IS NULL THEN
    RAISE EXCEPTION '096 PRE: financial_schema.financial_ledger_entries is absent';
  END IF;
  IF to_regclass('financial_schema.refund_instructions') IS NULL THEN
    RAISE EXCEPTION '096 PRE: financial_schema.refund_instructions is absent';
  END IF;
  IF to_regclass('financial_schema.settlement_requests') IS NULL THEN
    RAISE EXCEPTION '096 PRE: financial_schema.settlement_requests is absent';
  END IF;
  IF to_regclass('logistics_schema.dispute_cases') IS NULL THEN
    RAISE EXCEPTION '096 PRE: logistics_schema.dispute_cases is absent';
  END IF;
  IF to_regclass('financial_schema.recovery_obligations') IS NOT NULL THEN
    RAISE EXCEPTION '096 PRE: financial_schema.recovery_obligations already exists';
  END IF;
  IF to_regclass('financial_schema.chargeback_cases') IS NOT NULL THEN
    RAISE EXCEPTION '096 PRE: financial_schema.chargeback_cases already exists';
  END IF;
  -- The balance trigger may only be introduced when historical data already
  -- satisfies the invariant it enforces.
  IF EXISTS (
    SELECT 1
    FROM (
      SELECT transaction_reference,
             SUM(CASE WHEN debit_credit_type = 'DEBIT' THEN amount ELSE 0 END) AS debit_total,
             SUM(CASE WHEN debit_credit_type = 'CREDIT' THEN amount ELSE 0 END) AS credit_total
      FROM financial_schema.financial_ledger_entries
      WHERE is_deleted = FALSE
      GROUP BY transaction_reference
    ) t
    WHERE ABS(debit_total - credit_total) >= 0.005
  ) THEN
    RAISE EXCEPTION '096 PRE: historical ledger contains an unbalanced transaction; balance trigger cannot be added';
  END IF;
END
$ws2_foundation_pre$;

-- ============================================================
-- SECTION 1: Ledger audit / linkage columns
-- ============================================================
ALTER TABLE financial_schema.financial_ledger_entries
  ADD COLUMN IF NOT EXISTS reversal_of_transaction_reference VARCHAR(100),
  ADD COLUMN IF NOT EXISTS adjustment_reason TEXT,
  ADD COLUMN IF NOT EXISTS external_evidence_type VARCHAR(40)
    CHECK (
      external_evidence_type IS NULL
      OR external_evidence_type IN (
        'PROVIDER_WEBHOOK', 'BANK_STATEMENT', 'PROVIDER_STATEMENT', 'MANUAL_REVIEW'
      )
    );

ALTER TABLE financial_schema.financial_ledger_entries
  DROP CONSTRAINT IF EXISTS financial_ledger_entries_entry_type_check;

ALTER TABLE financial_schema.financial_ledger_entries
  ADD CONSTRAINT financial_ledger_entries_entry_type_check
  CHECK (entry_type IN (
    'ESCROW', 'PAYMENT', 'SETTLEMENT', 'FEE', 'REFUND',
    'CHARGEBACK', 'ADJUSTMENT', 'RECOVERY'
  ));

CREATE INDEX IF NOT EXISTS idx_financial_ledger_entries_reversal_of
  ON financial_schema.financial_ledger_entries(reversal_of_transaction_reference)
  WHERE reversal_of_transaction_reference IS NOT NULL;

-- ============================================================
-- SECTION 2: Conservation / balance invariant
-- ============================================================
CREATE OR REPLACE FUNCTION financial_schema.assert_ledger_transaction_balanced()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $fn$
DECLARE
  v_debit NUMERIC(14,2);
  v_credit NUMERIC(14,2);
  v_rows INTEGER;
BEGIN
  SELECT
    COALESCE(SUM(CASE WHEN debit_credit_type = 'DEBIT' THEN amount ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN debit_credit_type = 'CREDIT' THEN amount ELSE 0 END), 0),
    COUNT(*)
  INTO v_debit, v_credit, v_rows
  FROM financial_schema.financial_ledger_entries
  WHERE transaction_reference = NEW.transaction_reference
    AND is_deleted = FALSE;

  IF v_rows = 0 THEN
    RETURN NEW;
  END IF;

  IF v_debit = 0 OR v_credit = 0 THEN
    RAISE EXCEPTION 'LEDGER_TRANSACTION_INCOMPLETE: % requires at least one DEBIT and one CREDIT row', NEW.transaction_reference;
  END IF;

  IF ABS(v_debit - v_credit) >= 0.005 THEN
    RAISE EXCEPTION 'LEDGER_TRANSACTION_UNBALANCED: % debit % <> credit %',
      NEW.transaction_reference, v_debit, v_credit;
  END IF;

  RETURN NEW;
END;
$fn$;

DROP TRIGGER IF EXISTS trg_financial_ledger_entries_balanced ON financial_schema.financial_ledger_entries;
CREATE CONSTRAINT TRIGGER trg_financial_ledger_entries_balanced
  AFTER INSERT OR UPDATE ON financial_schema.financial_ledger_entries
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION financial_schema.assert_ledger_transaction_balanced();

-- ============================================================
-- SECTION 3: Append-only ledger protection
-- ============================================================
CREATE OR REPLACE FUNCTION financial_schema.prevent_ledger_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $fn$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'LEDGER_APPEND_ONLY: financial ledger entries cannot be deleted; record a linked adjustment instead';
  END IF;

  IF NEW.transaction_reference IS DISTINCT FROM OLD.transaction_reference
     OR NEW.entry_sequence IS DISTINCT FROM OLD.entry_sequence
     OR NEW.debit_credit_type IS DISTINCT FROM OLD.debit_credit_type
     OR NEW.amount IS DISTINCT FROM OLD.amount
     OR NEW.currency IS DISTINCT FROM OLD.currency
     OR NEW.source IS DISTINCT FROM OLD.source
     OR NEW.destination IS DISTINCT FROM OLD.destination
     OR NEW.entry_type IS DISTINCT FROM OLD.entry_type
     OR NEW.reversal_of_transaction_reference IS DISTINCT FROM OLD.reversal_of_transaction_reference
     OR NEW.adjustment_reason IS DISTINCT FROM OLD.adjustment_reason
     OR NEW.external_evidence_type IS DISTINCT FROM OLD.external_evidence_type
     OR NEW.created_by IS DISTINCT FROM OLD.created_by
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'LEDGER_APPEND_ONLY: financial columns are immutable after insert; use a linked adjustment entry';
  END IF;

  RETURN NEW;
END;
$fn$;

DROP TRIGGER IF EXISTS trg_financial_ledger_entries_immutable ON financial_schema.financial_ledger_entries;
CREATE TRIGGER trg_financial_ledger_entries_immutable
  BEFORE UPDATE OR DELETE ON financial_schema.financial_ledger_entries
  FOR EACH ROW EXECUTE FUNCTION financial_schema.prevent_ledger_mutation();

COMMENT ON FUNCTION financial_schema.assert_ledger_transaction_balanced() IS
  'I-7 WS2: per-transaction conservation invariant. Deferred so a multi-row transaction can be inserted atomically.';
COMMENT ON FUNCTION financial_schema.prevent_ledger_mutation() IS
  'I-7 WS2: append-only ledger. Financial columns cannot be updated or deleted; reconciliation/evidence columns remain writable.';

-- ============================================================
-- SECTION 4: Refund accounting columns
-- ============================================================
ALTER TABLE financial_schema.refund_instructions
  ADD COLUMN IF NOT EXISTS accounting_status VARCHAR(20) NOT NULL DEFAULT 'DEFERRED'
    CHECK (accounting_status IN ('DEFERRED', 'PENDING', 'RECOGNIZED', 'REVERSED', 'NOT_APPLICABLE')),
  ADD COLUMN IF NOT EXISTS accounting_recognized_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS ledger_transaction_reference VARCHAR(100),
  ADD COLUMN IF NOT EXISTS settlement_request_id UUID
    REFERENCES financial_schema.settlement_requests(id),
  ADD COLUMN IF NOT EXISTS funded_refund_amount NUMERIC(12,2) NOT NULL DEFAULT 0
    CHECK (funded_refund_amount >= 0),
  ADD COLUMN IF NOT EXISTS commission_reversal_amount NUMERIC(12,2) NOT NULL DEFAULT 0
    CHECK (commission_reversal_amount >= 0),
  ADD COLUMN IF NOT EXISTS recovery_refund_amount NUMERIC(12,2) NOT NULL DEFAULT 0
    CHECK (recovery_refund_amount >= 0);

ALTER TABLE financial_schema.refund_instructions
  DROP CONSTRAINT IF EXISTS refund_instructions_accounting_split_check;
ALTER TABLE financial_schema.refund_instructions
  ADD CONSTRAINT refund_instructions_accounting_split_check
  CHECK (
    accounting_status <> 'RECOGNIZED'
    OR (
      funded_refund_amount + commission_reversal_amount + recovery_refund_amount
      = amount
    )
  );

CREATE UNIQUE INDEX IF NOT EXISTS idx_refund_instructions_ledger_reference
  ON financial_schema.refund_instructions(ledger_transaction_reference)
  WHERE ledger_transaction_reference IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_refund_instructions_settlement
  ON financial_schema.refund_instructions(settlement_request_id)
  WHERE settlement_request_id IS NOT NULL;

COMMENT ON COLUMN financial_schema.refund_instructions.accounting_status IS
  'I-7 WS2: separate accounting lifecycle. DEFERRED until external confirmation; RECOGNIZED once the ledger pair exists.';
COMMENT ON COLUMN financial_schema.refund_instructions.funded_refund_amount IS
  'Portion of the refund paid from escrow held balance (funded by confirmed funding).';
COMMENT ON COLUMN financial_schema.refund_instructions.commission_reversal_amount IS
  'Proportional transporter commission reversal included in this refund.';
COMMENT ON COLUMN financial_schema.refund_instructions.recovery_refund_amount IS
  'Portion of the refund beyond held balance, recognised as a transporter recovery obligation (not recovered funds).';

-- ============================================================
-- SECTION 5: Settlement authoritative amount
-- ============================================================
ALTER TABLE financial_schema.settlement_requests
  ADD COLUMN IF NOT EXISTS authoritative_amount NUMERIC(12,2)
    CHECK (authoritative_amount IS NULL OR authoritative_amount > 0);

COMMENT ON COLUMN financial_schema.settlement_requests.authoritative_amount IS
  'I-7 WS2: the exact amount instructed/released. A FULL settlement resolves to the held balance, which may differ from settlement_amount.';

-- ============================================================
-- SECTION 6: Dispute split allocation
-- ============================================================
ALTER TABLE logistics_schema.dispute_cases
  ADD COLUMN IF NOT EXISTS resolution_refund_amount NUMERIC(12,2)
    CHECK (resolution_refund_amount IS NULL OR resolution_refund_amount >= 0),
  ADD COLUMN IF NOT EXISTS resolution_settlement_amount NUMERIC(12,2)
    CHECK (resolution_settlement_amount IS NULL OR resolution_settlement_amount >= 0);

COMMENT ON COLUMN logistics_schema.dispute_cases.resolution_refund_amount IS
  'I-7 WS2: explicit shipper refund amount for a SPLIT_SETTLEMENT decision.';
COMMENT ON COLUMN logistics_schema.dispute_cases.resolution_settlement_amount IS
  'I-7 WS2: explicit transporter release amount for a SPLIT_SETTLEMENT decision.';

-- ============================================================
-- SECTION 7: Post-settlement recovery obligations
-- ============================================================
CREATE TABLE financial_schema.recovery_obligations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  obligation_reference VARCHAR(64) NOT NULL UNIQUE,
  escrow_id UUID NOT NULL REFERENCES financial_schema.escrow_records(id),
  contract_id UUID,
  settlement_request_id UUID REFERENCES financial_schema.settlement_requests(id),
  refund_id UUID REFERENCES financial_schema.refund_instructions(id),
  transporter_id UUID REFERENCES auth.users(id),
  responsible_party_id UUID REFERENCES auth.users(id),
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  recovered_amount NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (recovered_amount >= 0),
  currency VARCHAR(3) NOT NULL CHECK (char_length(currency) = 3),
  status VARCHAR(30) NOT NULL DEFAULT 'OUTSTANDING'
    CHECK (status IN ('OUTSTANDING', 'PARTIALLY_RECOVERED', 'RECOVERED', 'CANCELLED')),
  reason TEXT NOT NULL,
  source VARCHAR(30) NOT NULL DEFAULT 'POST_SETTLEMENT_REFUND'
    CHECK (source IN ('POST_SETTLEMENT_REFUND')),
  created_by UUID REFERENCES auth.users(id),
  updated_by UUID REFERENCES auth.users(id),
  correlation_id UUID,
  version INTEGER NOT NULL DEFAULT 1,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT recovery_obligations_recovered_cap_check CHECK (recovered_amount <= amount),
  CONSTRAINT recovery_obligations_lifecycle_check CHECK (
    (status = 'OUTSTANDING' AND recovered_amount = 0)
    OR (status = 'PARTIALLY_RECOVERED' AND recovered_amount > 0 AND recovered_amount < amount)
    OR (status = 'RECOVERED' AND recovered_amount = amount)
    OR (status = 'CANCELLED')
  )
);

CREATE INDEX idx_recovery_obligations_escrow ON financial_schema.recovery_obligations(escrow_id);
CREATE INDEX idx_recovery_obligations_refund ON financial_schema.recovery_obligations(refund_id);
CREATE INDEX idx_recovery_obligations_status ON financial_schema.recovery_obligations(status);

COMMENT ON TABLE financial_schema.recovery_obligations IS
  'I-7 WS2: post-settlement refund recovery obligation. A receivable is not evidence that funds were recovered.';

CREATE TABLE financial_schema.recovery_receipts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  receipt_reference VARCHAR(64) NOT NULL UNIQUE,
  obligation_id UUID NOT NULL REFERENCES financial_schema.recovery_obligations(id),
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  currency VARCHAR(3) NOT NULL CHECK (char_length(currency) = 3),
  external_reference VARCHAR(255) NOT NULL,
  evidence_type VARCHAR(40) NOT NULL
    CHECK (evidence_type IN ('BANK_STATEMENT', 'PROVIDER_STATEMENT', 'MANUAL_REVIEW')),
  received_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  ledger_transaction_reference VARCHAR(100),
  recorded_by UUID REFERENCES auth.users(id),
  correlation_id UUID,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT recovery_receipts_external_reference_unique UNIQUE (obligation_id, external_reference)
);

CREATE INDEX idx_recovery_receipts_obligation ON financial_schema.recovery_receipts(obligation_id);

COMMENT ON TABLE financial_schema.recovery_receipts IS
  'I-7 WS2: an actual, externally evidenced recovery receipt. Only this table moves an obligation from outstanding to recovered.';

-- ============================================================
-- SECTION 8: Chargeback cases (separate lifecycle)
-- ============================================================
CREATE TABLE financial_schema.chargeback_cases (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  case_reference VARCHAR(64) NOT NULL UNIQUE,
  provider VARCHAR(50) NOT NULL CHECK (btrim(provider) <> ''),
  provider_case_reference VARCHAR(255) NOT NULL,
  payment_intent_id UUID REFERENCES financial_schema.payment_intents(id),
  escrow_id UUID REFERENCES financial_schema.escrow_records(id),
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  currency VARCHAR(3) NOT NULL CHECK (char_length(currency) = 3),
  status VARCHAR(20) NOT NULL DEFAULT 'RECEIVED'
    CHECK (status IN ('RECEIVED', 'UNDER_REVIEW', 'ACCEPTED', 'REJECTED', 'CLOSED')),
  reason_code VARCHAR(80),
  evidence JSONB NOT NULL DEFAULT '{}'::jsonb,
  decision_by UUID REFERENCES auth.users(id),
  decision_at TIMESTAMPTZ,
  resolution_summary TEXT,
  ledger_transaction_reference VARCHAR(100),
  created_by UUID REFERENCES auth.users(id),
  updated_by UUID REFERENCES auth.users(id),
  correlation_id UUID,
  version INTEGER NOT NULL DEFAULT 1,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT chargeback_cases_provider_reference_unique UNIQUE (provider, provider_case_reference),
  CONSTRAINT chargeback_cases_decision_check CHECK (
    status IN ('RECEIVED', 'UNDER_REVIEW')
    OR (decision_by IS NOT NULL AND decision_at IS NOT NULL AND resolution_summary IS NOT NULL)
  )
);

CREATE INDEX idx_chargeback_cases_escrow ON financial_schema.chargeback_cases(escrow_id);
CREATE INDEX idx_chargeback_cases_payment_intent ON financial_schema.chargeback_cases(payment_intent_id);
CREATE INDEX idx_chargeback_cases_status ON financial_schema.chargeback_cases(status);

COMMENT ON TABLE financial_schema.chargeback_cases IS
  'I-7 WS2: provider/bank chargeback lifecycle. Distinct from a platform refund. Accounting is recognised only on an authorized ACCEPTED decision.';

-- ============================================================
-- SECTION 9: Audit, RLS, grants
-- ============================================================
CREATE TRIGGER trg_recovery_obligations_financial_audit
  AFTER INSERT OR UPDATE OR DELETE ON financial_schema.recovery_obligations
  FOR EACH ROW EXECUTE FUNCTION financial_schema.audit_financial_change();
CREATE TRIGGER trg_recovery_receipts_financial_audit
  AFTER INSERT OR UPDATE OR DELETE ON financial_schema.recovery_receipts
  FOR EACH ROW EXECUTE FUNCTION financial_schema.audit_financial_change();
CREATE TRIGGER trg_chargeback_cases_financial_audit
  AFTER INSERT OR UPDATE OR DELETE ON financial_schema.chargeback_cases
  FOR EACH ROW EXECUTE FUNCTION financial_schema.audit_financial_change();

ALTER TABLE financial_schema.recovery_obligations ENABLE ROW LEVEL SECURITY;
ALTER TABLE financial_schema.recovery_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE financial_schema.chargeback_cases ENABLE ROW LEVEL SECURITY;

CREATE POLICY "recovery_obligations_read" ON financial_schema.recovery_obligations
  FOR SELECT TO authenticated
  USING (
    public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN')
    OR responsible_party_id = auth.uid()
    OR transporter_id = auth.uid()
  );

CREATE POLICY "recovery_receipts_read" ON financial_schema.recovery_receipts
  FOR SELECT TO authenticated
  USING (
    public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN')
    OR EXISTS (
      SELECT 1 FROM financial_schema.recovery_obligations o
      WHERE o.id = recovery_receipts.obligation_id
        AND (o.responsible_party_id = auth.uid() OR o.transporter_id = auth.uid())
    )
  );

CREATE POLICY "chargeback_cases_read" ON financial_schema.chargeback_cases
  FOR SELECT TO authenticated
  USING (public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN'));

REVOKE ALL ON TABLE financial_schema.recovery_obligations FROM PUBLIC;
REVOKE ALL ON TABLE financial_schema.recovery_receipts FROM PUBLIC;
REVOKE ALL ON TABLE financial_schema.chargeback_cases FROM PUBLIC;
REVOKE ALL ON TABLE financial_schema.recovery_obligations FROM anon, authenticated, service_role;
REVOKE ALL ON TABLE financial_schema.recovery_receipts FROM anon, authenticated, service_role;
REVOKE ALL ON TABLE financial_schema.chargeback_cases FROM anon, authenticated, service_role;

GRANT SELECT ON TABLE financial_schema.recovery_obligations TO authenticated, service_role;
GRANT SELECT ON TABLE financial_schema.recovery_receipts TO authenticated, service_role;
GRANT SELECT ON TABLE financial_schema.chargeback_cases TO authenticated, service_role;

-- ============================================================
-- SECTION 10: Post-conditions
-- ============================================================
DO $ws2_foundation_post$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT string_agg(col, ', ') INTO v_missing
  FROM (VALUES
    ('reversal_of_transaction_reference'),
    ('adjustment_reason'),
    ('external_evidence_type')
  ) AS t(col)
  WHERE NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'financial_schema'
      AND table_name = 'financial_ledger_entries'
      AND column_name = t.col
  );
  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION '096 POST: missing ledger columns: %', v_missing;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgname = 'trg_financial_ledger_entries_balanced'
      AND tgrelid = 'financial_schema.financial_ledger_entries'::regclass
      AND tgdeferrable AND tginitdeferred
  ) THEN
    RAISE EXCEPTION '096 POST: deferred ledger balance trigger is absent';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgname = 'trg_financial_ledger_entries_immutable'
      AND tgrelid = 'financial_schema.financial_ledger_entries'::regclass
  ) THEN
    RAISE EXCEPTION '096 POST: ledger immutability trigger is absent';
  END IF;

  FOR v_missing IN
    SELECT t.tbl FROM (VALUES
      ('financial_schema.recovery_obligations'),
      ('financial_schema.recovery_receipts'),
      ('financial_schema.chargeback_cases')
    ) AS t(tbl)
    WHERE NOT EXISTS (
      SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname || '.' || c.relname = t.tbl AND c.relrowsecurity
    )
  LOOP
    RAISE EXCEPTION '096 POST: RLS is not enabled on %', v_missing;
  END LOOP;

  IF has_table_privilege('authenticated', 'financial_schema.recovery_obligations', 'INSERT')
     OR has_table_privilege('authenticated', 'financial_schema.recovery_receipts', 'INSERT')
     OR has_table_privilege('authenticated', 'financial_schema.chargeback_cases', 'INSERT')
     OR has_table_privilege('service_role', 'financial_schema.recovery_obligations', 'INSERT')
     OR has_table_privilege('service_role', 'financial_schema.recovery_receipts', 'INSERT')
     OR has_table_privilege('service_role', 'financial_schema.chargeback_cases', 'INSERT') THEN
    RAISE EXCEPTION '096 POST: new financial tables expose direct INSERT privileges';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'financial_schema'
      AND table_name = 'refund_instructions'
      AND column_name = 'accounting_status'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'financial_schema'
      AND table_name = 'settlement_requests'
      AND column_name = 'authoritative_amount'
  ) THEN
    RAISE EXCEPTION '096 POST: refund/settlement accounting columns are absent';
  END IF;
END
$ws2_foundation_post$;

-- NexCargo Migration 077 — I-6.1 ledger reference width correction
--
-- Found by real PostgreSQL 17.11 execution of migration 076's execute_settlement().
-- 007 declared financial_schema.financial_ledger_entries.source/destination as
-- VARCHAR(50). The authoritative settlement ledger writes:
--   source      = 'AVAILABLE_FUNDS_'      || escrow_id::text  -> 52 characters
--   destination = 'TRANSPORTER_PAYABLE_'  || escrow_id::text  -> 58 characters
-- The insert therefore failed with 22001 "value too long for type character
-- varying(50)" before any ledger row or escrow/settlement mutation occurred.
--
-- This forward migration widens both columns to VARCHAR(100). It preserves every
-- existing value, does not rewrite the 6 existing ledger rows, and is safe to
-- re-run (widening to the same type is a no-op catalog change).
--
-- Migration 076 was patched with the same DDL for clean environments; on the
-- development database 076 was already recorded when the defect was found, so the
-- correction is applied as this separate forward migration.

ALTER TABLE financial_schema.financial_ledger_entries
  ALTER COLUMN source TYPE VARCHAR(100);

ALTER TABLE financial_schema.financial_ledger_entries
  ALTER COLUMN destination TYPE VARCHAR(100);

DO $i61_ref_width_post$
DECLARE
  v_src INTEGER;
  v_dst INTEGER;
BEGIN
  SELECT character_maximum_length INTO v_src FROM information_schema.columns
   WHERE table_schema='financial_schema' AND table_name='financial_ledger_entries' AND column_name='source';
  SELECT character_maximum_length INTO v_dst FROM information_schema.columns
   WHERE table_schema='financial_schema' AND table_name='financial_ledger_entries' AND column_name='destination';

  IF v_src IS NULL OR v_src < 58 THEN
    RAISE EXCEPTION '077 POST: source width % cannot hold TRANSPORTER_PAYABLE_<uuid>', v_src;
  END IF;
  IF v_dst IS NULL OR v_dst < 58 THEN
    RAISE EXCEPTION '077 POST: destination width % cannot hold the settlement reference', v_dst;
  END IF;
END
$i61_ref_width_post$;

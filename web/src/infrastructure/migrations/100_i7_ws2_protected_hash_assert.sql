-- ============================================================================
-- NexCargo Migration 100 - I-7 Workstream 2 Protected-Function Assertions
--
-- Purpose: prove that the accounting implementation did not weaken the I-6 / I-7
-- protected function contracts. The eight hashes pinned by migration 088 must be
-- byte-identical after 096-099. The WS2 accounting RPCs are asserted by marker.
--
-- This migration writes no financial data.
--
-- ROLLBACK: none required (assertions only). Forward-only.
-- ============================================================================

DO $ws2_hashes$
DECLARE
  v_hash TEXT;
  v_expected RECORD;
BEGIN
  FOR v_expected IN
    SELECT * FROM (VALUES
      ('approve_settlement',                  '762a6360e91aed28e439b78664ae74ea'),
      ('confirm_payment_via_webhook',         'a0c707f6a7dadb96bf675837bf5025fe'),
      ('initiate_payment_intent',             'a46b817f5b77e6afa99e64ad31a086f5'),
      ('accept_and_finalize_contract',        'c32f0e9dda8457837c9a515a024eaffe'),
      ('complete_contract',                   '587acdd250a4b7cc347fedd91321f736'),
      ('get_escrow_with_details',             'a3612afc7e9858f365a7db3ac51b9c6c'),
      ('update_platform_fee_config',          'b07ddb8422d658227283c8421f86ad1a'),
      ('raise_dispute_hold',                  '30ada0881601c8b9cad81be14966386d')
    ) AS t(fn_name, def_hash)
  LOOP
    SELECT md5(pg_get_functiondef(p.oid)) INTO v_hash
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = v_expected.fn_name
    ORDER BY p.oid
    LIMIT 1;

    IF v_hash IS NULL THEN
      RAISE EXCEPTION '100 POST: protected function % is absent', v_expected.fn_name;
    END IF;
    IF v_hash IS DISTINCT FROM v_expected.def_hash THEN
      RAISE EXCEPTION '100 POST: protected function % hash drifted (expected %, got %)',
        v_expected.fn_name, v_expected.def_hash, v_hash;
    END IF;
  END LOOP;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'escrow_financial_position'
  ) THEN
    RAISE EXCEPTION '100 POST: escrow_financial_position is absent';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'confirm_refund_via_webhook'
      AND pg_get_functiondef(p.oid) LIKE '%TXN-REFUND-RECOVERY-%'
  ) THEN
    RAISE EXCEPTION '100 POST: refund accounting recognition is not installed';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'decide_chargeback'
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'record_recovery_receipt'
  ) THEN
    RAISE EXCEPTION '100 POST: chargeback/recovery accounting RPCs are absent';
  END IF;

  -- No direct client write grants on any WS2 table.
  IF has_table_privilege('authenticated', 'financial_schema.recovery_obligations', 'INSERT')
     OR has_table_privilege('authenticated', 'financial_schema.recovery_receipts', 'INSERT')
     OR has_table_privilege('authenticated', 'financial_schema.chargeback_cases', 'INSERT')
     OR has_table_privilege('anon', 'financial_schema.recovery_obligations', 'SELECT')
     OR has_table_privilege('anon', 'financial_schema.financial_ledger_entries', 'INSERT') THEN
    RAISE EXCEPTION '100 POST: a WS2 table exposes an unintended direct privilege';
  END IF;
END
$ws2_hashes$;

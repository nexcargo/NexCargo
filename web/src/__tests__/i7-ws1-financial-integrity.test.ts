// I-7 Workstream 1 — Financial Integrity & Recovery guards
// Static migration/source guards plus reconciliation classification checks.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';

const read = (relative: string) => readFileSync(resolve(process.cwd(), relative), 'utf8');

const m091 = read('src/infrastructure/migrations/091_i742_refund_outbound_instructions.sql');
const m092 = read('src/infrastructure/migrations/092_i742_refund_external_confirmation.sql');
const m094 = read('src/infrastructure/migrations/094_i7_ws1_financial_integrity_repair.sql');
const m095 = read('src/infrastructure/migrations/095_i7_ws1_settlement_caller_scope.sql');
const reconciliation = read('src/modules/mod-013-financial-infrastructure/domain/services/reconciliation-service.ts');
const reconciliationRoute = read('src/app/api/reconciliation/[escrowId]/route.ts');
const ledgerService = read('src/modules/mod-013-financial-infrastructure/domain/services/ledger-entry-service.ts');
const refundWebhook = read('src/app/api/webhooks/refunds/route.ts');

describe('I-7 WS1 — canonical migration sources are reproducible', () => {
  it('091 declares p_status before the defaulted provider-reference parameter', () => {
    const fn = m091.slice(m091.indexOf('CREATE OR REPLACE FUNCTION public.submit_refund_execution'));
    const signature = fn.slice(0, fn.indexOf(')'));
    expect(signature.indexOf('p_status VARCHAR')).toBeGreaterThan(-1);
    expect(signature.indexOf('p_status VARCHAR')).toBeLessThan(signature.indexOf('p_provider_submission_reference'));
  });

  it('092 places the CONFIRMED idempotency guard before the ACCEPTED guard', () => {
    expect(m092.indexOf("v_refund.status = 'CONFIRMED'")).toBeGreaterThan(-1);
    expect(m092.indexOf("v_refund.status = 'CONFIRMED'")).toBeLessThan(m092.indexOf("v_instruction.status <> 'ACCEPTED'"));
  });

  it('092/093 return a failed refund to AUTHORIZED instead of stranding it', () => {
    expect(m092).toContain("SET status = 'AUTHORIZED'");
    expect(m092).toContain("'refund_status', 'AUTHORIZED'");
  });
});

describe('I-7 WS1 — migration 094 repair/recovery', () => {
  it('declares itself forward-only and does not replay 091-093', () => {
    expect(m094).toContain('094 - I-7 Workstream 1 Financial Integrity Repair');
    expect(m094).not.toContain('091_i742_refund_outbound_instructions');
    expect(m094).not.toContain('092_i742_refund_external_confirmation');
  });

  it('adds bounded refund, settlement and webhook recovery RPCs', () => {
    for (const fn of [
      'recover_refund_instruction',
      'recover_failed_settlement_instruction',
      'recover_provider_webhook_events',
    ]) {
      expect(m094).toContain(`FUNCTION public.${fn}`);
    }
    expect(m094).toContain('REFUND_RETRY_EXHAUSTED');
    expect(m094).toContain('SETTLEMENT_RETRY_EXHAUSTED');
    expect(m094).toContain('manual_review_event_ids');
  });

  it('keeps external confirmation distinct from accounting completion', () => {
    expect(m094).toContain("'accounting_status', 'DEFERRED'");
    expect(m094).toContain("'accounting_recognized', FALSE");
    expect(m094).not.toMatch(/INSERT INTO financial_schema\.financial_ledger_entries[\s\S]*refund/i);
  });

  it('re-verifies protected I-6/I-7 function hashes', () => {
    expect(m094).toContain('protected function % hash changed');
    expect(m094).toContain('a0c707f6a7dadb96bf675837bf5025fe');
  });

  it('removes direct DML that bypasses authoritative RPCs', () => {
    expect(m094).toContain('REVOKE INSERT, UPDATE, DELETE ON financial_schema.escrow_records');
    expect(m094).toContain('REVOKE INSERT, UPDATE, DELETE ON financial_schema.settlement_requests');
  });
});

describe('I-7 WS1 — migration 095 settlement caller scope', () => {
  it('requires the booking shipper or governance to create a settlement', () => {
    expect(m095).toContain('v_caller = v_booking.shipper_id');
    expect(m095).toContain("v_role IN ('ADMIN', 'SUPER_ADMIN')");
    expect(m095).toContain('ACCESS_DENIED: caller is not authorized to create settlement');
  });

  it('keeps the RPC authenticated-only and SECDEF', () => {
    expect(m095).toContain('SECURITY DEFINER');
    expect(m095).toContain('GRANT EXECUTE ON FUNCTION public.create_settlement_request');
    expect(m095).toContain('FROM PUBLIC');
    expect(m095).toContain('FROM anon');
  });
});

describe('I-7 WS1 — reconciliation uses canonical references', () => {
  it('uses TXN-PAY- and TXN-STL-INSTR- in the service and route', () => {
    expect(reconciliation).toContain('TXN-PAY-');
    expect(reconciliation).toContain('TXN-STL-INSTR-');
    expect(reconciliationRoute).toContain('TXN-PAY-');
    expect(reconciliationRoute).toContain('TXN-STL-INSTR-');
    expect(reconciliation).not.toContain('`pay-${');
    expect(reconciliation).not.toContain('`settle-${');
  });

  it('distinguishes issued instructions from external confirmation', () => {
    expect(reconciliation).toContain('pendingInstructionCount');
    expect(reconciliation).toContain("reconciliation_status !== 'ALIGNED'");
    expect(reconciliation).toContain('external_ledger_reference');
    expect(reconciliation).toContain('partialReleaseCount');
  });

  it('ledger utility emits canonical references', () => {
    expect(ledgerService).toContain('`TXN-PAY-${paymentIntentId}`');
    expect(ledgerService).toContain('`TXN-STL-INSTR-${settlementRequestId}`');
  });
});

describe('I-7 WS1 — refund event semantics', () => {
  it('emits external-confirmation semantics, not accounting completion', () => {
    expect(refundWebhook).toContain("eventType: 'refundExternallyConfirmed'");
    expect(refundWebhook).not.toContain("eventType: 'refundCompleted'");
    expect(refundWebhook).toContain('accountingStatus');
    expect(refundWebhook).toContain('accountingRecognized');
  });
});

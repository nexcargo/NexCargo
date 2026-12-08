// I-7-FIN-01 — Financial Release Finality
// Static regression guards for migration 088 and the application call graph.
// These read artifacts from disk; live database behaviour (grants, state
// transitions, idempotency) is verified separately against the development
// project in rolled-back transactions.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';

const read = (relative: string) => readFileSync(resolve(process.cwd(), relative), 'utf8');

const migration = read('src/infrastructure/migrations/088_i7_fin01_release_finality.sql');
const settlementService = read('src/infrastructure/services/settlement-execution-service.ts');
const settlementRoute = read('src/app/api/settlements/route.ts');
const settlementWebhook = read('src/app/api/webhooks/settlement/route.ts');
const disputeRoute = read('src/app/api/disputes/[id]/resolution/route.ts');
const eventStore = read('src/infrastructure/payments/provider-webhook-event-store.ts');

describe('I-7-FIN-01 — instruction vs confirmed execution', () => {
  it('execute_settlement issues an instruction and does not complete funds', () => {
    expect(migration).toContain("'action', 'settlement_instruction_issued'");
    expect(migration).toContain("'ledger_status', 'PENDING'");
    expect(migration).toContain("'funds_moved', false");
    expect(migration).toContain("'AWAITING_AUTHORISED_PROVIDER_CONFIRMATION'");
    expect(migration).toContain('bank_execution_reference = v_instruction_ref');
    expect(migration).toContain("v_instruction_ref := 'STL-INSTR-' || p_settlement_id::text");
    expect(migration).toContain("v_txn_ref := 'TXN-STL-INSTR-' || p_settlement_id::text");
  });

  it('preserves the I-6 contract-completion gate on instruction', () => {
    expect(migration).toContain('CONTRACT_NOT_COMPLETED');
    expect(migration).toContain("v_contract.acceptance_status <> 'COMPLETED'");
  });

  it('never writes ALIGNED ledger entries from the instruction function', () => {
    const instructionStart = migration.indexOf('CREATE OR REPLACE FUNCTION public.execute_settlement');
    const instructionEnd = migration.indexOf('CREATE OR REPLACE FUNCTION public.confirm_settlement_via_webhook');
    expect(instructionStart).toBeGreaterThan(-1);
    expect(instructionEnd).toBeGreaterThan(instructionStart);
    const instructionBody = migration.slice(instructionStart, instructionEnd);
    expect(instructionBody).not.toContain("'ALIGNED'");
  });
});

describe('I-7-FIN-01 — authoritative provider confirmation', () => {
  it('adds a confirmation RPC bound to the issued instruction', () => {
    expect(migration).toContain('CREATE OR REPLACE FUNCTION public.confirm_settlement_via_webhook');
    expect(migration).toContain('PROVIDER_REFERENCE_MISMATCH');
    expect(migration).toContain('SETTLEMENT_NOT_INSTRUCTED');
    expect(migration).toContain('CONFIRMED_AMOUNT_MISMATCH');
    expect(migration).toContain('CONFIRMED_CURRENCY_MISMATCH');
    expect(migration).toContain('CONFIRMED_RECIPIENT_MISMATCH');
    expect(migration).toContain('INSTRUCTION_LEDGER_UNBALANCED');
  });

  it('only the confirmation RPC promotes PENDING instructions to ALIGNED', () => {
    const confirmStart = migration.indexOf('CREATE OR REPLACE FUNCTION public.confirm_settlement_via_webhook');
    const confirmEnd = migration.indexOf('REVOKE ALL ON FUNCTION public.confirm_settlement_via_webhook');
    const confirmBody = migration.slice(confirmStart, confirmEnd);
    expect(confirmBody).toContain("reconciliation_status = 'ALIGNED'");
    expect(confirmBody).toContain("approval_status = 'EXECUTED'");
    expect(confirmBody).toContain("bank_confirmation_status = 'CONFIRMED'");
    expect(confirmBody).toContain('GET DIAGNOSTICS v_aligned_count = ROW_COUNT');
  });

  it('is service_role-only and fails closed for every other role', () => {
    expect(migration).toContain(
      'REVOKE ALL ON FUNCTION public.confirm_settlement_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM anon;',
    );
    expect(migration).toContain(
      'REVOKE ALL ON FUNCTION public.confirm_settlement_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) FROM authenticated;',
    );
    expect(migration).toContain(
      'GRANT EXECUTE ON FUNCTION public.confirm_settlement_via_webhook(UUID, VARCHAR, VARCHAR, NUMERIC, VARCHAR, UUID, UUID) TO service_role;',
    );
    expect(migration).toContain("IF COALESCE(auth.role(), '') <> 'service_role' THEN");
  });

  it('handles duplicate and late events without regressing confirmed completion', () => {
    expect(migration).toContain('settlement_already_executed');
    expect(migration).toContain('ignored_failure_after_execution');
    expect(migration).toContain("approval_status NOT IN ('APPROVED', 'FAILED')");
    expect(migration).toContain("approval_status = 'FAILED'");
  });
});

describe('I-7-FIN-01 — dispute decisions do not assert release', () => {
  it('resolves the dispute but leaves the escrow in DISPUTE_HOLD', () => {
    const fnStart = migration.indexOf('CREATE OR REPLACE FUNCTION public.resolve_dispute_financial_outcome');
    const fnEnd = migration.indexOf('CREATE OR REPLACE FUNCTION public.create_settlement_request');
    const body = migration.slice(fnStart, fnEnd);
    expect(body).toContain("'escrow_state_to', 'DISPUTE_HOLD'");
    expect(body).toContain("'settlement_instruction_required', true");
    expect(body).toContain("'funds_moved', false");
    expect(body).not.toContain('UPDATE financial_schema.escrow_records');
  });

  it('keeps the ADMIN/SUPER_ADMIN financial authority and excludes MODERATOR', () => {
    expect(migration).toContain("IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN");
    expect(migration).toContain('ACCESS_DENIED: only ADMIN or SUPER_ADMIN may resolve a dispute to a financial outcome');
  });
});

describe('I-7-FIN-01 — escrow finality and unresolved obligations', () => {
  it('refuses RELEASED/PARTIAL_RELEASE without an EXECUTED settlement', () => {
    expect(migration).toContain('RELEASE_NOT_CONFIRMED');
    expect(migration).toContain("approval_status = 'EXECUTED'");
  });

  it('refuses ESCROW_CLOSED while an obligation is unresolved', () => {
    expect(migration).toContain('UNRESOLVED_SETTLEMENT_OBLIGATION');
    expect(migration).toContain('UNRESOLVED_LEDGER_OBLIGATION');
    expect(migration).toContain("reconciliation_status = 'PENDING'");
  });

  it('keeps protected I-6/I-7 definitions unchanged', () => {
    for (const hash of [
      '762a6360e91aed28e439b78664ae74ea', // approve_settlement
      'a0c707f6a7dadb96bf675837bf5025fe', // confirm_payment_via_webhook
      'a46b817f5b77e6afa99e64ad31a086f5', // initiate_payment_intent
      'c32f0e9dda8457837c9a515a024eaffe', // accept_and_finalize_contract
      '587acdd250a4b7cc347fedd91321f736', // complete_contract
      'a3612afc7e9858f365a7db3ac51b9c6c', // get_escrow_with_details
      'b07ddb8422d658227283c8421f86ad1a', // update_platform_fee_config
      '30ada0881601c8b9cad81be14966386d', // raise_dispute_hold
    ]) {
      expect(migration).toContain(hash);
    }
  });
});

describe('I-7-FIN-01 — application call graph', () => {
  it('settlement webhook confirms through the authoritative RPC, not a state PATCH', () => {
    expect(settlementWebhook).toContain('confirm_settlement_via_webhook');
    expect(settlementWebhook).toContain('ingestProviderWebhookEvent');
    expect(settlementWebhook).toContain('p_provider_reference');
    expect(settlementWebhook).toContain('p_confirmed_amount');
    expect(settlementWebhook).toContain('p_recipient_id');
    expect(settlementWebhook).not.toMatch(/body:\s*JSON\.stringify\(\{\s*approval_status:/);
  });

  it('emits settlementCompleted only after confirmed external execution', () => {
    expect(settlementRoute).not.toContain("eventType: 'settlementCompleted'");
    expect(settlementWebhook).toContain("eventType: 'settlementCompleted'");
    expect(settlementWebhook).toContain('if (fundsMoved)');
  });

  it('settlement service exposes instruction and confirmation status', () => {
    expect(settlementService).toContain('instructionReference?: string');
    expect(settlementService).toContain('fundsMoved?: boolean');
    expect(settlementService).toContain('awaitingConfirmation?: boolean');
    expect(settlementService).toContain('fundsMoved: raw.funds_moved === true');
  });

  it('dispute route reports decision-only semantics', () => {
    // I-7 WS2 / D8: whether an instruction is required is now driven by the
    // explicitly allocated refund/settlement amounts, not a hard-coded true.
    expect(disputeRoute).toContain('settlementInstructionRequired:');
    expect(disputeRoute).toContain('refundInstructionRequired:');
    expect(disputeRoute).toContain('settlementAmount: result.settlement_amount');
    expect(disputeRoute).toContain('refundAmount: result.refund_amount');
    expect(disputeRoute).toContain('fundsMoved: false');
    expect(disputeRoute).toContain('remains in DISPUTE_HOLD');
  });

  it('durable event store accepts settlement-specific diagnostic fields', () => {
    expect(eventStore).toContain("'settlementId'");
    expect(eventStore).toContain("'recipientId'");
    expect(eventStore).toContain("'bankReference'");
  });
});

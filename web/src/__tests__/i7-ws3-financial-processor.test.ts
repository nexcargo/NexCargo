// NexCargo I-7 WS3 — controlled financial processor tests
//
// Verifies the two safety-critical properties of the processor:
//   * an accepted refund is recorded as ACCEPTED, never CONFIRMED;
//   * a submitted settlement is recorded as SUBMITTED, never EXECUTED.
// Provider adapters and Supabase are mocked; no network or database is touched.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { beforeEach, describe, expect, it, vi } from 'vitest';

const mocks = vi.hoisted(() => ({
  rpc: vi.fn(),
  getProviderConfig: vi.fn(),
  getAdapter: vi.fn(),
  loadReconciliationInputs: vi.fn(),
}));

vi.mock('@/infrastructure/database/supabase', () => ({ createAdminClient: vi.fn() }));
vi.mock('@/infrastructure/payment-providers/provider-config', () => ({
  getProviderConfig: mocks.getProviderConfig,
}));
vi.mock('@/infrastructure/payment-providers/provider-registry', () => ({
  paymentProviderRegistry: { get: mocks.getAdapter },
}));
vi.mock('@/modules/mod-013-financial-infrastructure/domain/services/reconciliation-input-service', () => ({
  loadReconciliationInputs: mocks.loadReconciliationInputs,
}));

import { FinancialProcessorService } from '@/infrastructure/services/financial-processor-service';

function fluent(rows: unknown[] = [], single: unknown = null) {
  const chain: Record<string, unknown> = {};
  for (const method of ['select', 'eq', 'in', 'not', 'order', 'limit']) {
    chain[method] = () => chain;
  }
  chain.maybeSingle = async () => ({ data: single, error: null });
  chain.then = (resolvePromise: (value: unknown) => unknown) =>
    Promise.resolve({ data: rows, error: null, count: rows.length }).then(resolvePromise);
  return chain;
}

function makeSupabase(tables: Record<string, ReturnType<typeof fluent>>) {
  return {
    rpc: mocks.rpc,
    schema: () => ({ from: (table: string) => tables[table] ?? fluent() }),
  };
}

const processor = new FinancialProcessorService();

describe('I-7 WS3 — refund submission runtime', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.getProviderConfig.mockReturnValue({ effectiveMode: 'sandbox', liveExecutionAuthorized: false });
  });

  it('records provider acceptance as ACCEPTED and never CONFIRMED', async () => {
    mocks.rpc.mockResolvedValue({ data: [{ id: 'instr-1', refund_id: 'refund-1', instruction_reference: 'REF-1', provider: 'MPESA' }], error: null });
    mocks.getAdapter.mockReturnValue({
      processRefund: vi.fn().mockResolvedValue({ success: true, refundReferenceId: 'SBX-REFUND-1', providerStatus: 'REFUNDED', message: 'ok' }),
    });
    const supabase = makeSupabase({
      refund_instructions: fluent([], { id: 'refund-1', payment_intent_id: 'pi-1', amount: 100, status: 'AUTHORIZED' }),
    });

    const report = await (processor as unknown as {
      processRefunds: (s: unknown, w: string, l: number, lease: number) => Promise<{ claimed: number; completed: number }>;
    }).processRefunds(supabase, 'worker', 10, 300);

    expect(report).toMatchObject({ claimed: 1, completed: 1 });
    const statuses = mocks.rpc.mock.calls.map((call) => call[1]?.p_status).filter(Boolean);
    expect(statuses).toContain('ACCEPTED');
    expect(statuses).not.toContain('CONFIRMED');
    const accept = mocks.rpc.mock.calls.find((call) => call[1]?.p_status === 'ACCEPTED');
    expect(accept?.[1]).toMatchObject({ p_provider_submission_reference: 'SBX-REFUND-1' });
  });

  it('records an adapter failure as FAILED without moving the refund', async () => {
    mocks.rpc.mockResolvedValue({ data: [{ id: 'instr-1', refund_id: 'refund-1', instruction_reference: 'REF-1', provider: 'MPESA' }], error: null });
    mocks.getAdapter.mockReturnValue({
      processRefund: vi.fn().mockResolvedValue({ success: false, refundReferenceId: null, providerStatus: 'NOT_FOUND', message: 'Payment not found' }),
    });
    const supabase = makeSupabase({
      refund_instructions: fluent([], { id: 'refund-1', payment_intent_id: 'pi-1', amount: 100, status: 'AUTHORIZED' }),
    });

    const report = await (processor as unknown as {
      processRefunds: (s: unknown, w: string, l: number, lease: number) => Promise<{ failed: number }>;
    }).processRefunds(supabase, 'worker', 10, 300);

    expect(report.failed).toBe(1);
    const failure = mocks.rpc.mock.calls.find((call) => call[1]?.p_status === 'FAILED');
    expect(failure?.[1]).toMatchObject({ p_status: 'FAILED' });
  });
});

describe('I-7 WS3 — settlement submission runtime', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.getProviderConfig.mockReturnValue({ effectiveMode: 'sandbox', liveExecutionAuthorized: false });
  });

  it('records submission as SUBMITTED, never EXECUTED', async () => {
    mocks.rpc.mockResolvedValue({
      data: [{ id: 'stl-1', escrow_id: 'esc-1', settlement_amount: 500, authoritative_amount: 500, settlement_type: 'FULL', created_by: 'user-1' }],
      error: null,
    });
    mocks.getAdapter.mockReturnValue({
      executeSettlement: vi.fn().mockResolvedValue({ success: true, settlementReferenceId: 'SBX-STL-1', providerStatus: 'EXECUTED', message: 'ok' }),
    });

    const supabase = makeSupabase({
      escrow_records: fluent([], { id: 'esc-1', contract_id: 'contract-1', amount: 500, currency: 'MZN' }),
      contracts: fluent([], { booking_id: 'booking-1' }),
      bookings: fluent([], { transporter_id: 'transporter-1' }),
    });

    const report = await (processor as unknown as {
      processSettlements: (s: unknown, w: string, l: number, lease: number) => Promise<{ claimed: number; completed: number }>;
    }).processSettlements(supabase, 'worker', 10, 300);

    expect(report).toMatchObject({ claimed: 1, completed: 1 });
    const record = mocks.rpc.mock.calls.find((call) => call[0] === 'record_settlement_submission');
    expect(record?.[1]).toMatchObject({ p_status: 'SUBMITTED', p_settlement_id: 'stl-1' });
    const statuses = mocks.rpc.mock.calls
      .filter((call) => call[0] === 'record_settlement_submission')
      .map((call) => call[1]?.p_status);
    expect(statuses).not.toContain('EXECUTED');
  });
});

describe('I-7 WS3 — source guarantees', () => {
  const processorSource = readFileSync(
    resolve(process.cwd(), 'src/infrastructure/services/financial-processor-service.ts'),
    'utf8',
  );
  const migration = readFileSync(
    resolve(process.cwd(), 'src/infrastructure/migrations/104_i7_ws3_essential_operations.sql'),
    'utf8',
  );

  it('never writes finality states from the processor', () => {
    expect(processorSource).not.toContain("p_status: 'EXECUTED'");
    expect(processorSource).not.toContain("submission_status = 'EXECUTED'");
    expect(processorSource).not.toContain("status: 'CONFIRMED'");
  });

  it('migration keeps submission RPCs service-role-only', () => {
    for (const fn of [
      'claim_pending_refund_submissions',
      'claim_pending_settlement_submissions',
      'record_settlement_submission',
      'record_reconciliation_exception',
    ]) {
      expect(migration).toContain(`REVOKE ALL ON FUNCTION public.${fn}`);
    }
    expect(migration).toContain('GRANT EXECUTE ON FUNCTION public.record_settlement_submission');
  });

  it('migration states that submission is not confirmation', () => {
    expect(migration).toContain('only provider confirmation sets EXECUTED');
    expect(migration).toContain('Advisory only');
  });
});

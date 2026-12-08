// NexCargo I-7 Workstream 2 — accounting reconciliation tests
// Scope: escrow-level conservation, refund/recovery/chargeback reconciliation and
// WS2 transfer-mirror ledger pair builders. Pure unit tests; no network access.

import { describe, it, expect } from 'vitest';
import {
  buildEscrowPosition,
  reconcileEscrow,
  type ReconciliationChargebackRecord,
  type ReconciliationRecoveryObligationRecord,
  type ReconciliationRecoveryReceiptRecord,
  type ReconciliationRefundRecord,
} from '@/modules/mod-013-financial-infrastructure/domain/services/reconciliation-service';
import {
  createChargebackPair,
  createRecoveryReceiptPair,
  createRefundLedgerPairs,
} from '@/modules/mod-013-financial-infrastructure/domain/services/ledger-entry-service';
import { CurrencyCode } from '@/shared/types/enums';
import type { FinancialLedgerEntryRecord } from '@/modules/mod-013-financial-infrastructure/infrastructure/repositories/financial-ledger-repository';
import type { PaymentIntentRecord } from '@/modules/mod-005-escrow/infrastructure/repositories/payment-intent-repository';
import type { SettlementRequestRecord } from '@/modules/mod-013-financial-infrastructure/infrastructure/repositories/settlement-request-repository';

const intent = (over: Partial<PaymentIntentRecord> & { id: string }): PaymentIntentRecord =>
  ({
    escrow_id: 'esc-1',
    amount: 1000,
    currency: CurrencyCode.MZN,
    payment_method: 'MPESA',
    status: 'CONFIRMED',
    idempotency_key: `idem-${over.id}`,
    fee_amount: 0,
    is_deleted: false,
    created_at: new Date(),
    updated_at: new Date(),
    version: 1,
    ...over,
  }) as unknown as PaymentIntentRecord;

const settlement = (over: Partial<SettlementRequestRecord> & { id: string } & Record<string, unknown>): SettlementRequestRecord =>
  ({
    escrow_id: 'esc-1',
    trigger_event: 'DELIVERY_CONFIRMED',
    requested_by_module: 'MOD-003',
    approval_status: 'EXECUTED',
    settlement_type: 'FULL',
    settlement_amount: 400,
    retry_count: 0,
    is_deleted: false,
    created_at: new Date(),
    updated_at: new Date(),
    version: 1,
    ...over,
  }) as unknown as SettlementRequestRecord;

const entry = (over: Partial<FinancialLedgerEntryRecord>): FinancialLedgerEntryRecord =>
  ({
    id: over.id ?? 'le',
    transaction_reference: over.transaction_reference ?? 'TXN-PAY-x',
    entry_sequence: over.entry_sequence ?? 1,
    debit_credit_type: over.debit_credit_type ?? 'DEBIT',
    amount: over.amount ?? 0,
    currency: over.currency ?? CurrencyCode.MZN,
    source: 'src',
    destination: 'dst',
    entry_type: over.entry_type ?? 'ADJUSTMENT',
    reconciliation_status: over.reconciliation_status ?? 'ALIGNED',
    external_ledger_reference: over.external_ledger_reference ?? 'ext-ref',
    is_deleted: false,
    created_at: new Date(),
    updated_at: new Date(),
    version: 1,
  }) as unknown as FinancialLedgerEntryRecord;

const mirror = (ref: string, amount: number): FinancialLedgerEntryRecord[] => [
  entry({ id: `${ref}-d`, transaction_reference: ref, entry_sequence: 1, debit_credit_type: 'DEBIT', amount }),
  entry({ id: `${ref}-c`, transaction_reference: ref, entry_sequence: 2, debit_credit_type: 'CREDIT', amount }),
];

const refund = (over: Partial<ReconciliationRefundRecord> & { id: string }): ReconciliationRefundRecord => ({
  escrow_id: 'esc-1',
  amount: 300,
  funded_refund_amount: 300,
  commission_reversal_amount: 0,
  recovery_refund_amount: 0,
  status: 'CONFIRMED',
  accounting_status: 'RECOGNIZED',
  currency: 'MZN',
  ...over,
});

describe('buildEscrowPosition', () => {
  it('counts refunded intents as historical funding and conserves value', () => {
    const position = buildEscrowPosition({
      escrow_amount: 1000,
      paymentIntents: [
        intent({ id: 'pi-1', amount: 900 }),
        // D7 REFUNDED intents remain historical funding; the DB enum is widened
        // by migration 101 but the generated TS union may lag.
        intent({ id: 'pi-2', amount: 100, status: 'REFUNDED' as never }),
      ],
      settlementRequests: [
        settlement({ id: 'sr-1', settlement_amount: 400, authoritative_amount: 400 }),
        settlement({ id: 'sr-2', approval_status: 'APPROVED', settlement_amount: 100 }),
      ],
      refunds: [
        refund({ id: 'r-1', amount: 200, funded_refund_amount: 200 }),
        refund({ id: 'r-2', amount: 50, funded_refund_amount: 50, status: 'AUTHORIZED' }),
      ],
      chargebacks: [
        { id: 'cb-1', escrow_id: 'esc-1', amount: 25, status: 'RECEIVED' },
        { id: 'cb-2', escrow_id: 'esc-1', amount: 75, status: 'ACCEPTED', ledger_transaction_reference: 'TXN-CB-cb-2' },
      ],
    });

    expect(position.confirmed_funding).toBe(1000);
    expect(position.intent_total).toBe(1000);
    expect(position.overfunding_amount).toBe(0);
    expect(position.funding_exceeds_escrow).toBe(false);
    expect(position.confirmed_settlements).toBe(400);
    expect(position.reserved_settlements).toBe(100);
    expect(position.confirmed_refunds_funded).toBe(200);
    expect(position.reserved_refunds_funded).toBe(50);
    expect(position.chargeback_open).toBe(25);
    expect(position.chargeback_accepted).toBe(75);
    expect(position.held_balance).toBe(150);
    expect(position.refundable_balance).toBe(650);
  });

  it('reports overfunding explicitly while keeping the funding cap', () => {
    const position = buildEscrowPosition({
      escrow_amount: 1000,
      paymentIntents: [intent({ id: 'pi-1', amount: 1200 })],
      settlementRequests: [],
      refunds: [],
    });

    expect(position.confirmed_funding).toBe(1000);
    expect(position.intent_total).toBe(1200);
    expect(position.overfunding_amount).toBe(200);
    expect(position.funding_exceeds_escrow).toBe(true);
    expect(position.held_balance).toBe(1000);
  });
});

describe('reconcileEscrow (WS2)', () => {
  const baseInputs = () => ({
    intents: [intent({ id: 'pi-1', amount: 1000 })],
    settlements: [settlement({ id: 'sr-1', settlement_amount: 400, authoritative_amount: 400 })],
    refunds: [refund({ id: 'r-1' })],
  });

  it('returns ALIGNED and a balanced conservation identity', () => {
    const { intents, settlements, refunds } = baseInputs();
    const ledger = [...mirror('TXN-PAY-pi-1', 1000), ...mirror('TXN-STL-INSTR-sr-1', 400), ...mirror('TXN-REFUND-r-1', 300)];
    const position = buildEscrowPosition({
      escrow_amount: 1000,
      paymentIntents: intents,
      settlementRequests: settlements,
      refunds,
    });

    const result = reconcileEscrow('esc-1', intents, ledger, settlements, { refunds, position });

    expect(result.alignment).toBe('ALIGNED');
    expect(result.mismatchCount).toBe(0);
    expect(result.conservation?.balanced).toBe(true);
    expect(result.conservation?.held_balance).toBe(300);
    expect(result.totalFundedRefundAmount).toBe(300);
    expect(result.totalExecutedAmount).toBe(400);
  });

  it('detects a confirmed refund without its justified ledger pair', () => {
    const { intents, settlements, refunds } = baseInputs();
    const ledger = [...mirror('TXN-PAY-pi-1', 1000), ...mirror('TXN-STL-INSTR-sr-1', 400)];
    const position = buildEscrowPosition({ escrow_amount: 1000, paymentIntents: intents, settlementRequests: settlements, refunds });

    const result = reconcileEscrow('esc-1', intents, ledger, settlements, { refunds, position });

    expect(result.alignment).toBe('MISMATCH_DETECTED');
    expect(result.mismatches.some((m) => m.type === 'REFUND_MISMATCH')).toBe(true);
  });

  it('reconciles recovery receipts against their obligation and reports outstanding value', () => {
    const { intents, settlements, refunds } = baseInputs();
    const obligations: ReconciliationRecoveryObligationRecord[] = [
      { id: 'ob-1', escrow_id: 'esc-1', amount: 100, recovered_amount: 40, status: 'PARTIALLY_RECOVERED', currency: 'MZN' },
    ];
    const receipts: ReconciliationRecoveryReceiptRecord[] = [
      { id: 'rc-1', obligation_id: 'ob-1', amount: 40, ledger_transaction_reference: 'TXN-RCV-rc-1' },
    ];
    const ledger = [
      ...mirror('TXN-PAY-pi-1', 1000),
      ...mirror('TXN-STL-INSTR-sr-1', 400),
      ...mirror('TXN-REFUND-r-1', 300),
      ...mirror('TXN-RCV-rc-1', 40),
    ];
    const position = buildEscrowPosition({ escrow_amount: 1000, paymentIntents: intents, settlementRequests: settlements, refunds });

    const result = reconcileEscrow('esc-1', intents, ledger, settlements, {
      refunds,
      recoveryObligations: obligations,
      recoveryReceipts: receipts,
      position,
    });

    expect(result.alignment).toBe('ALIGNED');
    expect(result.totalRecoveryObligationAmount).toBe(100);
    expect(result.totalRecoveredAmount).toBe(40);
  });

  it('treats an open chargeback hold as PENDING and an accepted one as recognised', () => {
    const { intents, settlements, refunds } = baseInputs();
    const openChargebacks: ReconciliationChargebackRecord[] = [
      { id: 'cb-1', escrow_id: 'esc-1', amount: 100, status: 'UNDER_REVIEW' },
    ];
    const ledger = [...mirror('TXN-PAY-pi-1', 1000), ...mirror('TXN-STL-INSTR-sr-1', 400), ...mirror('TXN-REFUND-r-1', 300)];
    const openPosition = buildEscrowPosition({
      escrow_amount: 1000,
      paymentIntents: intents,
      settlementRequests: settlements,
      refunds,
      chargebacks: openChargebacks,
    });
    const openResult = reconcileEscrow('esc-1', intents, ledger, settlements, {
      refunds,
      chargebacks: openChargebacks,
      position: openPosition,
    });
    expect(openResult.alignment).toBe('PENDING');
    expect(openResult.totalChargebackOpenAmount).toBe(100);

    const acceptedChargebacks: ReconciliationChargebackRecord[] = [
      { id: 'cb-2', escrow_id: 'esc-1', amount: 100, status: 'ACCEPTED', ledger_transaction_reference: 'TXN-CB-cb-2' },
    ];
    const acceptedLedger = [...ledger, ...mirror('TXN-CB-cb-2', 100)];
    const acceptedPosition = buildEscrowPosition({
      escrow_amount: 1000,
      paymentIntents: intents,
      settlementRequests: settlements,
      refunds,
      chargebacks: acceptedChargebacks,
    });
    const acceptedResult = reconcileEscrow('esc-1', intents, acceptedLedger, settlements, {
      refunds,
      chargebacks: acceptedChargebacks,
      position: acceptedPosition,
    });
    expect(acceptedResult.alignment).toBe('ALIGNED');
    expect(acceptedResult.totalChargebackAcceptedAmount).toBe(100);
  });

  it('flags a conservation identity that does not balance', () => {
    const { intents, settlements, refunds } = baseInputs();
    const ledger = [...mirror('TXN-PAY-pi-1', 1000), ...mirror('TXN-STL-INSTR-sr-1', 400), ...mirror('TXN-REFUND-r-1', 300)];
    const position = {
      ...buildEscrowPosition({ escrow_amount: 1000, paymentIntents: intents, settlementRequests: settlements, refunds }),
      held_balance: 999,
    };

    const result = reconcileEscrow('esc-1', intents, ledger, settlements, { refunds, position });

    expect(result.alignment).toBe('MISMATCH_DETECTED');
    expect(result.mismatches.some((m) => m.type === 'CONSERVATION_MISMATCH')).toBe(true);
  });

  it('reports confirmed funding above the escrow amount as a discrepancy', () => {
    const intents = [intent({ id: 'pi-1', amount: 1200 })];
    const settlements: SettlementRequestRecord[] = [];
    const refunds: ReconciliationRefundRecord[] = [];
    const ledger = mirror('TXN-PAY-pi-1', 1200);
    const position = buildEscrowPosition({
      escrow_amount: 1000,
      paymentIntents: intents,
      settlementRequests: settlements,
      refunds,
    });

    const result = reconcileEscrow('esc-1', intents, ledger, settlements, { refunds, position });

    expect(result.alignment).toBe('MISMATCH_DETECTED');
    expect(result.mismatches.some((m) => m.type === 'FUNDING_OVERFUNDED')).toBe(true);
    expect(result.conservation?.confirmed_funding).toBe(1000);
    expect(result.conservation?.overfunding_amount).toBe(200);
  });
});

describe('WS2 transfer-mirror builders', () => {
  it('builds funded, recovery and commission-reversal pairs with unique references', () => {
    const pairs = createRefundLedgerPairs({
      refundId: 'r-1',
      fundedAmount: 300,
      commissionReversalAmount: 15,
      recoveryAmount: 285,
      currency: CurrencyCode.MZN,
    });

    expect(pairs).toHaveLength(6);
    expect(pairs.filter((p) => p.transactionReference === 'TXN-REFUND-r-1')).toHaveLength(2);
    expect(pairs.filter((p) => p.transactionReference === 'TXN-REFUND-RECOVERY-r-1')).toHaveLength(2);
    expect(pairs.filter((p) => p.transactionReference === 'TXN-REFUND-FEE-r-1')).toHaveLength(2);
    for (const ref of ['TXN-REFUND-r-1', 'TXN-REFUND-RECOVERY-r-1', 'TXN-REFUND-FEE-r-1']) {
      const rows = pairs.filter((p) => p.transactionReference === ref);
      expect(rows[0].amount).toBe(rows[1].amount);
      expect(rows[0].source).toBe(rows[1].source);
      expect(rows[0].destination).toBe(rows[1].destination);
    }
  });

  it('builds a balanced recovery receipt pair and chargeback pair', () => {
    const recovery = createRecoveryReceiptPair('rc-1', 40, CurrencyCode.MZN);
    const chargeback = createChargebackPair('cb-1', 100, CurrencyCode.ZAR);
    expect(recovery).toHaveLength(2);
    expect(chargeback).toHaveLength(2);
    expect(recovery[0].entryType).toBe('RECOVERY');
    expect(chargeback[0].entryType).toBe('CHARGEBACK');
    expect(chargeback[0].amount).toBe(chargeback[1].amount);
  });
});

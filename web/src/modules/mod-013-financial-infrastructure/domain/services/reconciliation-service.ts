// NexCargo C4-III — Reconciliation Service (On-Demand)
// Authorized by: HAO C4-III Authorization (2026-09-08)
// Authority: MOD-013 §6.3, MOD-005 §7.6 (Reconciliation Rule), C4 Readiness R11
// Scope: On-demand reconciliation comparing internal financial records with available provider confirmations.
//        Does NOT do scheduled batch reconciliation (deferred per ESS-001F §8.2).
//
// I-7 Workstream 1 corrections:
//   * Uses the canonical ledger references written by the authoritative RPCs:
//       payment    -> TXN-PAY-<payment_intent_id>
//       settlement -> TXN-STL-INSTR-<settlement_id>
//   * Distinguishes an issued internal instruction (bank_execution_reference set,
//     approval_status still APPROVED) from an externally confirmed execution
//     (approval_status EXECUTED with ALIGNED ledger entries and an external
//     ledger reference). An issued-but-unconfirmed instruction is PENDING, not a
//     mismatch, because no provider evidence exists yet.
//   * A FAILED instruction never counts as funds moved, and a settlement marked
//     EXECUTED without external ledger evidence is a mismatch.
//   * MILESTONE settlements resolve to PARTIAL_RELEASE; FULL settlements resolve
//     to RELEASED. Both outcomes are counted without inventing provider evidence.

import type { FinancialLedgerEntryRecord } from '@/modules/mod-013-financial-infrastructure/infrastructure/repositories/financial-ledger-repository';
import type { SettlementRequestRecord } from '@/modules/mod-013-financial-infrastructure/infrastructure/repositories/settlement-request-repository';
import type { PaymentIntentRecord } from '@/modules/mod-005-escrow/infrastructure/repositories/payment-intent-repository';

// ============================================================
// Types
// ============================================================

export interface ReconciliationResult {
  escrowId: string;
  alignment: 'ALIGNED' | 'MISMATCH_DETECTED' | 'PENDING';
  totalPaymentAmount: number;
  totalConfirmedAmount: number;
  totalSettlementAmount: number;
  totalExecutedAmount: number;
  mismatchCount: number;
  mismatches: ReconciliationMismatch[];
  /** Instructions issued internally but not yet externally confirmed. */
  pendingInstructionCount: number;
  /** Executed MILESTONE settlements (escrow resolves to PARTIAL_RELEASE). */
  partialReleaseCount: number;
  /** Executed FULL settlements (escrow resolves to RELEASED). */
  fullReleaseCount: number;
  /** I-7 WS2: confirmed refunds, split by how they were funded. */
  totalRefundedAmount: number;
  totalFundedRefundAmount: number;
  totalRecoveryObligationAmount: number;
  totalRecoveredAmount: number;
  totalChargebackAcceptedAmount: number;
  totalChargebackOpenAmount: number;
  /** I-7 WS2 conservation identity, or null when no position can be derived. */
  conservation: (EscrowFinancialPosition & { balanced: boolean; difference: number }) | null;
}

export interface ReconciliationMismatch {
  type:
    | 'UNRECORDED_PAYMENT'
    | 'UNCONFIRMED_LEDGER_ENTRY'
    | 'AMOUNT_DISCREPANCY'
    | 'SETTLEMENT_MISMATCH'
    | 'REFUND_MISMATCH'
    | 'RECOVERY_MISMATCH'
    | 'CHARGEBACK_MISMATCH'
    | 'FUNDING_OVERFUNDED'
    | 'CONSERVATION_MISMATCH';
  description: string;
  expected?: number;
  actual?: number;
  currency?: string;
  referenceId?: string;
}

// ------------------------------------------------------------------
// I-7 WS2 accounting views (structural, so the service stays pure and
// independent of generated repository types while migrations settle).
// ------------------------------------------------------------------

export interface ReconciliationRefundRecord {
  id: string;
  escrow_id: string;
  amount: number | string;
  funded_refund_amount?: number | string | null;
  commission_reversal_amount?: number | string | null;
  recovery_refund_amount?: number | string | null;
  status: string;
  accounting_status?: string | null;
  ledger_transaction_reference?: string | null;
  currency?: string | null;
}

export interface ReconciliationRecoveryObligationRecord {
  id: string;
  escrow_id: string;
  amount: number | string;
  recovered_amount: number | string;
  status: string;
  currency?: string | null;
}

export interface ReconciliationRecoveryReceiptRecord {
  id: string;
  obligation_id: string;
  amount: number | string;
  ledger_transaction_reference?: string | null;
}

export interface ReconciliationChargebackRecord {
  id: string;
  escrow_id: string;
  amount: number | string;
  status: string;
  ledger_transaction_reference?: string | null;
  currency?: string | null;
}

/** Mirrors public.escrow_financial_position() for reporting purposes only. */
export interface EscrowFinancialPosition {
  escrow_amount: number;
  /** Historical confirmed funding, still capped at escrow_amount. */
  confirmed_funding: number;
  /** Sum of confirmed/refunded intents before the escrow cap. */
  intent_total: number;
  /** intent_total minus escrow_amount; explicit, never silently discarded. */
  overfunding_amount: number;
  funding_exceeds_escrow: boolean;
  confirmed_settlements: number;
  reserved_settlements: number;
  confirmed_refunds_total: number;
  confirmed_refunds_funded: number;
  reserved_refunds_total: number;
  reserved_refunds_funded: number;
  recovery_outstanding: number;
  chargeback_open: number;
  chargeback_accepted: number;
  held_balance: number;
  refundable_balance: number;
}

export interface ReconciliationWs2Context {
  refunds?: ReconciliationRefundRecord[];
  recoveryObligations?: ReconciliationRecoveryObligationRecord[];
  recoveryReceipts?: ReconciliationRecoveryReceiptRecord[];
  chargebacks?: ReconciliationChargebackRecord[];
  /** Pre-computed position; when omitted it is derived from the records above. */
  position?: EscrowFinancialPosition | null;
}

const AMOUNT_TOLERANCE = 0.005;

const paymentRef = (id: string) => `TXN-PAY-${id}`;
const settlementRef = (id: string) => `TXN-STL-INSTR-${id}`;
const refundRef = (id: string) => `TXN-REFUND-${id}`;
const refundRecoveryRef = (id: string) => `TXN-REFUND-RECOVERY-${id}`;
const refundFeeRef = (id: string) => `TXN-REFUND-FEE-${id}`;
const recoveryReceiptRef = (id: string) => `TXN-RCV-${id}`;
const chargebackRef = (id: string) => `TXN-CB-${id}`;

const money = (value: number | string | null | undefined): number => Number(value ?? 0);

function isBalanced(entries: FinancialLedgerEntryRecord[]): boolean {
  const net = entries.reduce(
    (sum, e) => sum + (e.debit_credit_type === 'DEBIT' ? Number(e.amount) : -Number(e.amount)),
    0,
  );
  return Math.abs(net) < AMOUNT_TOLERANCE;
}

function debitTotal(entries: FinancialLedgerEntryRecord[]): number {
  return entries
    .filter((e) => e.debit_credit_type === 'DEBIT')
    .reduce((sum, e) => sum + Number(e.amount), 0);
}

function authoritativeAmount(s: SettlementRequestRecord): number {
  const authoritative = (s as unknown as { authoritative_amount?: number | string | null }).authoritative_amount;
  return money(authoritative ?? s.settlement_amount);
}

// ------------------------------------------------------------------
// I-7 WS2: escrow-level conservation position.
// The database function public.escrow_financial_position() is the
// enforcement authority; this mirror exists so reconciliation can report the
// same identity without a second network round trip.
// ------------------------------------------------------------------

export function buildEscrowPosition(input: {
  escrow_amount: number;
  paymentIntents: PaymentIntentRecord[];
  settlementRequests: SettlementRequestRecord[];
  refunds: ReconciliationRefundRecord[];
  chargebacks?: ReconciliationChargebackRecord[];
}): EscrowFinancialPosition {
  // Confirmed funding is historical: a fully refunded intent is still funding
  // that was received and paid back out.
  const intentTotal = input.paymentIntents
    .filter((p) => p.status === 'CONFIRMED' || (p.status as string) === 'REFUNDED')
    .reduce((sum, p) => sum + money(p.amount), 0);
  const confirmedFunding = Math.min(money(input.escrow_amount), intentTotal);
  const overfunding = Math.max(intentTotal - money(input.escrow_amount), 0);

  const confirmedSettlements = input.settlementRequests
    .filter((s) => s.approval_status === 'EXECUTED')
    .reduce((sum, s) => sum + authoritativeAmount(s), 0);
  const reservedSettlements = input.settlementRequests
    .filter((s) => s.approval_status === 'APPROVED')
    .reduce((sum, s) => sum + authoritativeAmount(s), 0);

  const confirmedRefunds = input.refunds.filter((r) => r.status === 'CONFIRMED');
  const reservedRefunds = input.refunds.filter(
    (r) => r.status === 'AUTHORIZED' || r.status === 'AWAITING_EXTERNAL_CONFIRMATION',
  );
  const confirmedRefundsTotal = confirmedRefunds.reduce((sum, r) => sum + money(r.amount), 0);
  const confirmedRefundsFunded = confirmedRefunds.reduce((sum, r) => sum + money(r.funded_refund_amount), 0);
  const reservedRefundsTotal = reservedRefunds.reduce((sum, r) => sum + money(r.amount), 0);
  const reservedRefundsFunded = reservedRefunds.reduce((sum, r) => sum + money(r.funded_refund_amount), 0);

  const chargebacks = input.chargebacks ?? [];
  const chargebackOpen = chargebacks
    .filter((c) => c.status === 'RECEIVED' || c.status === 'UNDER_REVIEW')
    .reduce((sum, c) => sum + money(c.amount), 0);
  const chargebackAccepted = chargebacks
    .filter((c) => Boolean(c.ledger_transaction_reference))
    .reduce((sum, c) => sum + money(c.amount), 0);

  const heldBalance =
    confirmedFunding -
    confirmedSettlements -
    reservedSettlements -
    confirmedRefundsFunded -
    reservedRefundsFunded -
    chargebackOpen -
    chargebackAccepted;

  const refundableBalance =
    confirmedFunding -
    confirmedRefundsTotal -
    reservedRefundsTotal -
    chargebackOpen -
    chargebackAccepted;

  return {
    escrow_amount: money(input.escrow_amount),
    confirmed_funding: confirmedFunding,
    intent_total: intentTotal,
    overfunding_amount: overfunding,
    funding_exceeds_escrow: overfunding > 0,
    confirmed_settlements: confirmedSettlements,
    reserved_settlements: reservedSettlements,
    confirmed_refunds_total: confirmedRefundsTotal,
    confirmed_refunds_funded: confirmedRefundsFunded,
    reserved_refunds_total: reservedRefundsTotal,
    reserved_refunds_funded: reservedRefundsFunded,
    recovery_outstanding: 0,
    chargeback_open: chargebackOpen,
    chargeback_accepted: chargebackAccepted,
    held_balance: heldBalance,
    refundable_balance: refundableBalance,
  };
}

/**
 * Performs on-demand reconciliation for a given escrow.
 * Compares:
 *   - Payment intents (confirmed vs unconfirmed)
 *   - Ledger entries (created vs expected pairs)
 *   - Settlement requests (instructed vs externally confirmed)
 */
export function reconcileEscrow(
  escrowId: string,
  paymentIntents: PaymentIntentRecord[],
  ledgerEntries: FinancialLedgerEntryRecord[],
  settlementRequests: SettlementRequestRecord[],
  ws2: ReconciliationWs2Context = {},
): ReconciliationResult {
  const mismatches: ReconciliationMismatch[] = [];
  let pendingInstructionCount = 0;
  let partialReleaseCount = 0;
  let fullReleaseCount = 0;

  const refunds = ws2.refunds ?? [];
  const recoveryObligations = ws2.recoveryObligations ?? [];
  const recoveryReceipts = ws2.recoveryReceipts ?? [];
  const chargebacks = ws2.chargebacks ?? [];

  const entriesFor = (reference: string) => ledgerEntries.filter((e) => e.transaction_reference === reference);

  // Calculate totals
  const totalPaymentAmount = paymentIntents.reduce((sum, p) => sum + Number(p.amount), 0);
  // I-7 WS2: REFUNDED intents were externally confirmed funding before they were
  // paid back, so they still count toward confirmed historic funding.
  const totalConfirmedAmount = paymentIntents
    .filter(p => p.status === 'CONFIRMED' || (p.status as string) === 'REFUNDED')
    .reduce((sum, p) => sum + Number(p.amount), 0);
  const totalSettlementAmount = settlementRequests.reduce((sum, s) => sum + Number(s.settlement_amount), 0);
  const totalExecutedAmount = settlementRequests
    .filter(s => s.approval_status === 'EXECUTED')
    .reduce((sum, s) => sum + authoritativeAmount(s), 0);

  // Check 1: Every CONFIRMED payment should have one balanced canonical ledger pair.
  const confirmedPayments = paymentIntents.filter(p => p.status === 'CONFIRMED');
  for (const pi of confirmedPayments) {
    const txRef = paymentRef(pi.id);
    const relatedEntries = ledgerEntries.filter(e => e.transaction_reference === txRef);

    if (relatedEntries.length === 0) {
      mismatches.push({
        type: 'UNRECORDED_PAYMENT',
        description: `Confirmed payment ${pi.id} has no ledger entries (${txRef})`,
        expected: 2, // debit + credit pair
        actual: 0,
        currency: pi.currency,
        referenceId: pi.id,
      });
    } else if (relatedEntries.length !== 2 || !isBalanced(relatedEntries)) {
      mismatches.push({
        type: 'UNRECORDED_PAYMENT',
        description: `Confirmed payment ${pi.id} does not have one balanced debit+credit pair (${relatedEntries.length} entries)`,
        expected: 2,
        actual: relatedEntries.length,
        currency: pi.currency,
        referenceId: pi.id,
      });
    } else if (Math.abs(debitTotal(relatedEntries) - Number(pi.amount)) > AMOUNT_TOLERANCE) {
      mismatches.push({
        type: 'AMOUNT_DISCREPANCY',
        description: `Payment amount ${pi.amount} does not match ledger debit total ${debitTotal(relatedEntries)}`,
        expected: Number(pi.amount),
        actual: debitTotal(relatedEntries),
        currency: pi.currency,
        referenceId: pi.id,
      });
    }
  }

  // Check 2: Settlement instructions must reconcile against external evidence.
  for (const sr of settlementRequests) {
    const txRef = settlementRef(sr.id);
    const relatedEntries = ledgerEntries.filter(e => e.transaction_reference === txRef);
    const hasInstruction = Boolean(sr.bank_execution_reference);

    if (sr.approval_status === 'EXECUTED') {
      if (sr.settlement_type === 'MILESTONE') {
        partialReleaseCount += 1;
      } else if (sr.settlement_type === 'FULL') {
        fullReleaseCount += 1;
      }

      if (relatedEntries.length === 0) {
        mismatches.push({
          type: 'SETTLEMENT_MISMATCH',
          description: `Executed settlement ${sr.id} has no ledger entries (${txRef})`,
          expected: 2,
          actual: 0,
          currency: undefined,
          referenceId: sr.id,
        });
        continue;
      }

      if (relatedEntries.some(e => e.reconciliation_status !== 'ALIGNED')) {
        mismatches.push({
          type: 'SETTLEMENT_MISMATCH',
          description: `Executed settlement ${sr.id} has ledger entries not marked ALIGNED; external confirmation is not evidenced`,
          referenceId: sr.id,
        });
      }

      if (relatedEntries.some(e => !e.external_ledger_reference)) {
        mismatches.push({
          type: 'SETTLEMENT_MISMATCH',
          description: `Executed settlement ${sr.id} is missing an external ledger reference; provider confirmation is not evidenced`,
          referenceId: sr.id,
        });
      }

      if (!isBalanced(relatedEntries)) {
        mismatches.push({
          type: 'SETTLEMENT_MISMATCH',
          description: `Executed settlement ${sr.id} ledger is not balanced`,
          referenceId: sr.id,
        });
      } else if (Math.abs(debitTotal(relatedEntries) - authoritativeAmount(sr)) > AMOUNT_TOLERANCE) {
        mismatches.push({
          type: 'AMOUNT_DISCREPANCY',
          description: `Settlement amount ${authoritativeAmount(sr)} does not match ledger debit total ${debitTotal(relatedEntries)}`,
          expected: authoritativeAmount(sr),
          actual: debitTotal(relatedEntries),
          referenceId: sr.id,
        });
      }
      continue;
    }

    if (sr.approval_status === 'APPROVED' && hasInstruction) {
      pendingInstructionCount += 1;
      if (relatedEntries.length === 0) {
        mismatches.push({
          type: 'SETTLEMENT_MISMATCH',
          description: `Settlement instruction ${sr.id} was issued but has no ledger entries (${txRef})`,
          expected: 2,
          actual: 0,
          referenceId: sr.id,
        });
      }
      continue;
    }

    if (sr.approval_status === 'FAILED') {
      // A failed provider instruction must not carry confirmed external evidence.
      if (relatedEntries.some(e => e.reconciliation_status === 'ALIGNED' || e.external_ledger_reference)) {
        mismatches.push({
          type: 'SETTLEMENT_MISMATCH',
          description: `Failed settlement ${sr.id} carries ledger evidence of external confirmation`,
          referenceId: sr.id,
        });
      } else {
        pendingInstructionCount += 1;
      }
    }
  }

  // ----------------------------------------------------------------
  // I-7 WS2 checks: refunds, recovery obligations, chargebacks and the
  // escrow-level conservation identity.
  // ----------------------------------------------------------------
  let totalRefundedAmount = 0;
  let totalFundedRefundAmount = 0;
  let totalRecoveryObligationAmount = 0;
  let totalRecoveredAmount = 0;
  let totalChargebackAcceptedAmount = 0;
  let totalChargebackOpenAmount = 0;
  let pendingRefundCount = 0;
  let pendingChargebackCount = 0;

  const checkWs2Pair = (
    reference: string,
    expected: number,
    mismatchType: ReconciliationMismatch['type'],
    descriptionPrefix: string,
    referenceId: string,
    currency?: string,
  ): void => {
    const rows = entriesFor(reference);
    if (rows.length !== 2 || !isBalanced(rows)) {
      mismatches.push({
        type: mismatchType,
        description: `${descriptionPrefix} does not have one balanced debit+credit pair (${reference})`,
        expected: 2,
        actual: rows.length,
        currency,
        referenceId,
      });
      return;
    }
    if (rows.some((e) => e.reconciliation_status !== 'ALIGNED' || !e.external_ledger_reference)) {
      mismatches.push({
        type: mismatchType,
        description: `${descriptionPrefix} is not aligned to external evidence (${reference})`,
        referenceId,
      });
    }
    if (Math.abs(debitTotal(rows) - expected) > AMOUNT_TOLERANCE) {
      mismatches.push({
        type: 'AMOUNT_DISCREPANCY',
        description: `${descriptionPrefix} amount ${expected} does not match ledger debit total ${debitTotal(rows)}`,
        expected,
        actual: debitTotal(rows),
        currency,
        referenceId,
      });
    }
  };

  for (const refund of refunds) {
    if (refund.status !== 'CONFIRMED') {
      if (
        refund.status === 'REQUESTED' ||
        refund.status === 'AUTHORIZED' ||
        refund.status === 'AWAITING_EXTERNAL_CONFIRMATION'
      ) {
        pendingRefundCount += 1;
      }
      continue;
    }

    const amount = money(refund.amount);
    const funded = money(refund.funded_refund_amount);
    const commission = money(refund.commission_reversal_amount);
    const recovery = money(refund.recovery_refund_amount);
    totalRefundedAmount += amount;
    totalFundedRefundAmount += funded;

    if (refund.accounting_status !== 'RECOGNIZED') {
      mismatches.push({
        type: 'REFUND_MISMATCH',
        description: `Confirmed refund ${refund.id} is not accounting RECOGNIZED`,
        referenceId: refund.id,
        currency: refund.currency ?? undefined,
      });
      continue;
    }

    if (Math.abs(funded + commission + recovery - amount) > AMOUNT_TOLERANCE) {
      mismatches.push({
        type: 'REFUND_MISMATCH',
        description: `Refund ${refund.id} split ${funded}+${commission}+${recovery} does not equal its amount ${amount}`,
        expected: amount,
        actual: funded + commission + recovery,
        referenceId: refund.id,
        currency: refund.currency ?? undefined,
      });
    }

    if (funded > 0) {
      checkWs2Pair(refundRef(refund.id), funded, 'REFUND_MISMATCH', 'Refund escrow movement', refund.id, refund.currency ?? undefined);
    }
    if (recovery > 0) {
      checkWs2Pair(refundRecoveryRef(refund.id), recovery, 'REFUND_MISMATCH', 'Refund recovery movement', refund.id, refund.currency ?? undefined);
    }
    if (commission > 0) {
      checkWs2Pair(refundFeeRef(refund.id), commission, 'REFUND_MISMATCH', 'Commission reversal movement', refund.id, refund.currency ?? undefined);
    }
  }

  for (const obligation of recoveryObligations) {
    const amount = money(obligation.amount);
    const recovered = money(obligation.recovered_amount);
    const receipts = recoveryReceipts.filter((r) => r.obligation_id === obligation.id);
    const receiptTotal = receipts.reduce((sum, r) => sum + money(r.amount), 0);
    totalRecoveryObligationAmount += amount;
    totalRecoveredAmount += recovered;

    if (Math.abs(receiptTotal - recovered) > AMOUNT_TOLERANCE) {
      mismatches.push({
        type: 'RECOVERY_MISMATCH',
        description: `Recovery obligation ${obligation.id} records ${recovered} recovered but receipts total ${receiptTotal}`,
        expected: recovered,
        actual: receiptTotal,
        referenceId: obligation.id,
        currency: obligation.currency ?? undefined,
      });
    }
    if (obligation.status === 'RECOVERED' && Math.abs(recovered - amount) > AMOUNT_TOLERANCE) {
      mismatches.push({
        type: 'RECOVERY_MISMATCH',
        description: `Recovery obligation ${obligation.id} is RECOVERED but recovered ${recovered} <> ${amount}`,
        referenceId: obligation.id,
        currency: obligation.currency ?? undefined,
      });
    }

    for (const receipt of receipts) {
      if (!receipt.ledger_transaction_reference) continue;
      checkWs2Pair(
        recoveryReceiptRef(receipt.id),
        money(receipt.amount),
        'RECOVERY_MISMATCH',
        'Recovery receipt movement',
        receipt.id,
        obligation.currency ?? undefined,
      );
    }
  }

  for (const chargeback of chargebacks) {
    const amount = money(chargeback.amount);
    const hasLedger = Boolean(chargeback.ledger_transaction_reference);

    if (chargeback.status === 'RECEIVED' || chargeback.status === 'UNDER_REVIEW') {
      pendingChargebackCount += 1;
      totalChargebackOpenAmount += amount;
      if (hasLedger) {
        mismatches.push({
          type: 'CHARGEBACK_MISMATCH',
          description: `Open chargeback ${chargeback.id} already carries recognised ledger accounting`,
          referenceId: chargeback.id,
          currency: chargeback.currency ?? undefined,
        });
      }
      continue;
    }

    if (chargeback.status === 'ACCEPTED' || chargeback.status === 'CLOSED') {
      if (hasLedger) {
        totalChargebackAcceptedAmount += amount;
        checkWs2Pair(chargebackRef(chargeback.id), amount, 'CHARGEBACK_MISMATCH', 'Chargeback movement', chargeback.id, chargeback.currency ?? undefined);
      } else if (chargeback.status === 'ACCEPTED') {
        // A closed case may be closed after rejection; an ACCEPTED case without
        // accounting is always a mismatch.
        mismatches.push({
          type: 'CHARGEBACK_MISMATCH',
          description: `Accepted chargeback ${chargeback.id} has no recognised ledger accounting`,
          referenceId: chargeback.id,
          currency: chargeback.currency ?? undefined,
        });
      }
      continue;
    }

    if (chargeback.status === 'REJECTED' && hasLedger) {
      mismatches.push({
        type: 'CHARGEBACK_MISMATCH',
        description: `Rejected chargeback ${chargeback.id} carries recognised ledger accounting`,
        referenceId: chargeback.id,
        currency: chargeback.currency ?? undefined,
      });
    }
  }

  let conservation: (EscrowFinancialPosition & { balanced: boolean; difference: number }) | null = null;
  if (ws2.position) {
    const p = ws2.position;
    const identityTotal =
      money(p.confirmed_settlements) +
      money(p.confirmed_refunds_funded) +
      money(p.reserved_settlements) +
      money(p.reserved_refunds_funded) +
      money(p.chargeback_open) +
      money(p.chargeback_accepted) +
      money(p.held_balance);
    const difference = identityTotal - money(p.confirmed_funding);
    const expectedFunding = Math.min(money(p.escrow_amount), totalConfirmedAmount);
    const balanced =
      Math.abs(difference) < AMOUNT_TOLERANCE &&
      Math.abs(money(p.confirmed_settlements) - totalExecutedAmount) < AMOUNT_TOLERANCE &&
      Math.abs(money(p.confirmed_refunds_funded) - totalFundedRefundAmount) < AMOUNT_TOLERANCE &&
      Math.abs(money(p.confirmed_funding) - expectedFunding) < AMOUNT_TOLERANCE;

    conservation = { ...p, balanced, difference };

    // B: overfunding is a discrepancy, not a silent cap. confirmed_funding stays
    // capped for availability semantics; the excess is reported separately.
    if (p.funding_exceeds_escrow) {
      mismatches.push({
        type: 'FUNDING_OVERFUNDED',
        description:
          `Confirmed funding exceeds the escrow amount: intents ${money(p.intent_total)} > escrow ${money(p.escrow_amount)}; ` +
          `overfunding ${money(p.overfunding_amount)} is not covered by the escrow`,
        expected: money(p.escrow_amount),
        actual: money(p.intent_total),
      });
    }

    if (!balanced) {
      mismatches.push({
        type: 'CONSERVATION_MISMATCH',
        description:
          `Conservation identity failed: funding ${p.confirmed_funding} <> settlements ${p.confirmed_settlements} + ` +
          `funded refunds ${p.confirmed_refunds_funded} + reserved ${money(p.reserved_settlements) + money(p.reserved_refunds_funded)} + ` +
          `held ${p.held_balance}`,
        expected: money(p.confirmed_funding),
        actual: identityTotal,
      });
    }
  }

  // Determine overall alignment
  let alignment: 'ALIGNED' | 'MISMATCH_DETECTED' | 'PENDING';

  if (mismatches.length > 0) {
    alignment = 'MISMATCH_DETECTED';
  } else if (
    pendingInstructionCount > 0 ||
    pendingRefundCount > 0 ||
    pendingChargebackCount > 0 ||
    paymentIntents.some(p => p.status === 'INITIATED' || p.status === 'PENDING') ||
    settlementRequests.some(s => s.approval_status === 'PENDING' || s.approval_status === 'APPROVED')
  ) {
    alignment = 'PENDING';
  } else {
    alignment = 'ALIGNED';
  }

  return {
    escrowId,
    alignment,
    totalPaymentAmount,
    totalConfirmedAmount,
    totalSettlementAmount,
    totalExecutedAmount,
    mismatchCount: mismatches.length,
    mismatches,
    pendingInstructionCount,
    partialReleaseCount,
    fullReleaseCount,
    totalRefundedAmount,
    totalFundedRefundAmount,
    totalRecoveryObligationAmount,
    totalRecoveredAmount,
    totalChargebackAcceptedAmount,
    totalChargebackOpenAmount,
    conservation,
  };
}

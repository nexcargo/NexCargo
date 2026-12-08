// NexCargo C4-III — Ledger Entry Creation Utility
// Authorized by: HAO C4-III Authorization (2026-09-08)
// Authority: MOD-013 §4.4 (Financial Ledger Mirror), ESS-001F §7 (Ledger System)
// Scope: Generates double-entry debit+credit pairs for payment confirmation and settlement execution.
//        Produces structured data ready for INSERT into financial_ledger_entries table.

import { CurrencyCode } from '@/shared/types/enums';

// ============================================================
// Types
// ============================================================

export interface LedgerEntryPair {
  transactionReference: string;
  entrySequence: number; // 1 = debit, 2 = credit
  debitCreditType: 'DEBIT' | 'CREDIT';
  amount: number;
  currency: CurrencyCode;
  source: string;
  destination: string;
  entryType: 'PAYMENT' | 'SETTLEMENT' | 'ESCROW' | 'FEE' | 'REFUND' | 'RECOVERY' | 'CHARGEBACK' | 'ADJUSTMENT';
}

/**
 * Creates a double-entry debit+credit pair for payment confirmation.
 * Per MOD-013 §4.4: "Every transaction must be double-entry recorded."
 * 
 * Example: Payment received → DEBIT escrow_fund_held / CREDIT shipper_payout_pending
 */
export function createPaymentLedgerPair(
  paymentIntentId: string,
  amount: number,
  currency: CurrencyCode,
): LedgerEntryPair[] {
  const reference = `TXN-PAY-${paymentIntentId}`;

  return [
    {
      transactionReference: reference,
      entrySequence: 1,
      debitCreditType: 'DEBIT',
      amount,
      currency,
      source: 'escrow_fund_held',
      destination: 'shipper_payout_pending',
      entryType: 'PAYMENT',
    },
    {
      transactionReference: reference,
      entrySequence: 2,
      debitCreditType: 'CREDIT',
      amount,
      currency,
      source: 'shipper_payout_pending',
      destination: 'escrow_fund_held',
      entryType: 'PAYMENT',
    },
  ];
}

/**
 * Creates a double-entry debit+credit pair for settlement execution.
 * 
 * Example: Settlement released → DEBIT shipper_payout_pending / CREDIT transporter_payable
 */
export function createSettlementLedgerPair(
  settlementRequestId: string,
  amount: number,
  currency: CurrencyCode,
): LedgerEntryPair[] {
  const reference = `TXN-STL-INSTR-${settlementRequestId}`;

  return [
    {
      transactionReference: reference,
      entrySequence: 1,
      debitCreditType: 'DEBIT',
      amount,
      currency,
      source: 'shipper_payout_pending',
      destination: 'transporter_payable',
      entryType: 'SETTLEMENT',
    },
    {
      transactionReference: reference,
      entrySequence: 2,
      debitCreditType: 'CREDIT',
      amount,
      currency,
      source: 'transporter_payable',
      destination: 'shipper_payout_pending',
      entryType: 'SETTLEMENT',
    },
  ];
}

// ============================================================
// I-7 WS2 transfer-mirror pairs
//
// The WS2 accounting model does NOT introduce a chart of accounts or a
// conventional two-legged double-entry chain. Each transaction reference is a
// single mirrored transfer: one DEBIT row and one CREDIT row of equal amount
// with the SAME source/destination. The pair proves conservation and external
// evidence; it is not an account balance calculation.
//
// These builders mirror the authoritative SQL in migrations 098/099.
// ============================================================

function transferMirrorPair(
  reference: string,
  amount: number,
  currency: CurrencyCode,
  source: string,
  destination: string,
  entryType: LedgerEntryPair['entryType'],
): LedgerEntryPair[] {
  return [
    {
      transactionReference: reference,
      entrySequence: 1,
      debitCreditType: 'DEBIT',
      amount,
      currency,
      source,
      destination,
      entryType,
    },
    {
      transactionReference: reference,
      entrySequence: 2,
      debitCreditType: 'CREDIT',
      amount,
      currency,
      source,
      destination,
      entryType,
    },
  ];
}

export interface RefundLedgerComponents {
  refundId: string;
  fundedAmount: number;
  commissionReversalAmount: number;
  recoveryAmount: number;
  currency: CurrencyCode;
}

/**
 * Builds the refund recognition pairs:
 *   funded     TXN-REFUND-<id>          escrow held -> external refund clearing
 *   recovery   TXN-REFUND-RECOVERY-<id> transporter receivable -> clearing
 *   commission TXN-REFUND-FEE-<id>      commission reversal -> clearing
 */
export function createRefundLedgerPairs(components: RefundLedgerComponents): LedgerEntryPair[] {
  const currency = components.currency;
  const pairs: LedgerEntryPair[] = [];

  if (components.fundedAmount > 0) {
    pairs.push(
      ...transferMirrorPair(
        `TXN-REFUND-${components.refundId}`,
        components.fundedAmount,
        currency,
        'AVAILABLE_FUNDS_ESCROW',
        `EXTERNAL_REFUND_CLEARING_${currency}`,
        'REFUND',
      ),
    );
  }
  if (components.recoveryAmount > 0) {
    pairs.push(
      ...transferMirrorPair(
        `TXN-REFUND-RECOVERY-${components.refundId}`,
        components.recoveryAmount,
        currency,
        `REFUND_RECEIVABLE_TRANSPORTER_${currency}`,
        `EXTERNAL_REFUND_CLEARING_${currency}`,
        'RECOVERY',
      ),
    );
  }
  if (components.commissionReversalAmount > 0) {
    pairs.push(
      ...transferMirrorPair(
        `TXN-REFUND-FEE-${components.refundId}`,
        components.commissionReversalAmount,
        currency,
        `PLATFORM_COMMISSION_REVERSAL_${currency}`,
        `EXTERNAL_REFUND_CLEARING_${currency}`,
        'FEE',
      ),
    );
  }

  return pairs;
}

/** TXN-RCV-<receipt id>: externally evidenced recovery receipt. */
export function createRecoveryReceiptPair(
  receiptId: string,
  amount: number,
  currency: CurrencyCode,
): LedgerEntryPair[] {
  return transferMirrorPair(
    `TXN-RCV-${receiptId}`,
    amount,
    currency,
    `EXTERNAL_RECOVERY_CLEARING_${currency}`,
    `REFUND_RECEIVABLE_TRANSPORTER_${currency}`,
    'RECOVERY',
  );
}

/** TXN-CB-<chargeback id>: accepted chargeback outflow (never a settlement reversal). */
export function createChargebackPair(
  chargebackId: string,
  amount: number,
  currency: CurrencyCode,
): LedgerEntryPair[] {
  return transferMirrorPair(
    `TXN-CB-${chargebackId}`,
    amount,
    currency,
    `CHARGEBACK_RECEIVABLE_${currency}`,
    `CHARGEBACK_CLEARING_${currency}`,
    'CHARGEBACK',
  );
}

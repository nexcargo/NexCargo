// NexCargo I-7 WS3 - reconciliation input loader
//
// Authority: MOD-013 §6.3, MOD-005 §7.6, ESS-001F §8.
//
// Extracted from the on-demand route so the same canonical reads are used by the
// controlled reconciliation runner. It performs no writes and invents no bank
// evidence: only internal records and existing external-confirmation fields.

import type { SupabaseClient } from '@supabase/supabase-js';
import {
  buildEscrowPosition,
  reconcileEscrow,
} from '@/modules/mod-013-financial-infrastructure/domain/services/reconciliation-service';
import type {
  ReconciliationChargebackRecord,
  ReconciliationRecoveryObligationRecord,
  ReconciliationRecoveryReceiptRecord,
  ReconciliationRefundRecord,
  ReconciliationResult,
} from '@/modules/mod-013-financial-infrastructure/domain/services/reconciliation-service';
import type { PaymentIntentRecord } from '@/modules/mod-005-escrow/infrastructure/repositories/payment-intent-repository';
import type { FinancialLedgerEntryRecord } from '@/modules/mod-013-financial-infrastructure/infrastructure/repositories/financial-ledger-repository';
import type { SettlementRequestRecord } from '@/modules/mod-013-financial-infrastructure/infrastructure/repositories/settlement-request-repository';

export interface LoadedEscrow {
  id: string;
  contract_id: string | null;
  amount: number | string;
  state?: string | null;
}

export interface ReconciliationInputs {
  escrow: LoadedEscrow;
  paymentIntents: Record<string, unknown>[];
  settlementRequests: Record<string, unknown>[];
  refunds: Record<string, unknown>[];
  recoveryObligations: Record<string, unknown>[];
  recoveryReceipts: Record<string, unknown>[];
  chargebacks: Record<string, unknown>[];
  ledgerEntries: Record<string, unknown>[];
  result: ReconciliationResult;
}

export type LoadReconciliationResult =
  | { ok: true; data: ReconciliationInputs }
  | { ok: false; notFound: boolean; message: string };

function errMessage(error: unknown, fallback: string): string {
  if (error && typeof error === 'object' && 'message' in error) {
    const message = (error as { message?: unknown }).message;
    if (typeof message === 'string' && message) return message;
  }
  return fallback;
}

export async function loadReconciliationInputs(
  supabase: SupabaseClient,
  escrowId: string,
): Promise<LoadReconciliationResult> {
  const { data: escrow, error: escrowError } = await supabase
    .schema('financial_schema').from('escrow_records')
    .select('id, contract_id, amount, state')
    .eq('id', escrowId)
    .eq('is_deleted', false)
    .maybeSingle();

  if (escrowError) {
    return { ok: false, notFound: false, message: errMessage(escrowError, 'Failed to query escrow') };
  }
  if (!escrow) {
    return { ok: false, notFound: true, message: 'Escrow not found' };
  }

  const { data: paymentIntents, error: piError } = await supabase
    .schema('financial_schema').from('payment_intents')
    .select('*')
    .eq('escrow_id', escrowId)
    .eq('is_deleted', false);
  if (piError) {
    return { ok: false, notFound: false, message: errMessage(piError, 'Failed to query payment intents') };
  }

  const { data: settlementRequests, error: srError } = await supabase
    .schema('financial_schema').from('settlement_requests')
    .select('*')
    .eq('escrow_id', escrowId)
    .eq('is_deleted', false);
  if (srError) {
    return { ok: false, notFound: false, message: errMessage(srError, 'Failed to query settlement requests') };
  }

  const { data: refunds, error: refundError } = await supabase
    .schema('financial_schema').from('refund_instructions')
    .select('id, escrow_id, amount, funded_refund_amount, commission_reversal_amount, recovery_refund_amount, status, accounting_status, ledger_transaction_reference, currency')
    .eq('escrow_id', escrowId)
    .eq('is_deleted', false);
  if (refundError) {
    return { ok: false, notFound: false, message: errMessage(refundError, 'Failed to query refunds') };
  }

  const { data: recoveryObligations, error: obligationError } = await supabase
    .schema('financial_schema').from('recovery_obligations')
    .select('id, escrow_id, amount, recovered_amount, status, currency')
    .eq('escrow_id', escrowId)
    .eq('is_deleted', false);
  if (obligationError) {
    return { ok: false, notFound: false, message: errMessage(obligationError, 'Failed to query recovery obligations') };
  }

  let recoveryReceipts: Record<string, unknown>[] = [];
  const obligationIds = (recoveryObligations ?? []).map((o: { id: string }) => o.id);
  if (obligationIds.length > 0) {
    const { data: receiptData, error: receiptError } = await supabase
      .schema('financial_schema').from('recovery_receipts')
      .select('id, obligation_id, amount, ledger_transaction_reference')
      .in('obligation_id', obligationIds)
      .eq('is_deleted', false);
    if (receiptError) {
      return { ok: false, notFound: false, message: errMessage(receiptError, 'Failed to query recovery receipts') };
    }
    recoveryReceipts = receiptData ?? [];
  }

  const { data: chargebacks, error: chargebackError } = await supabase
    .schema('financial_schema').from('chargeback_cases')
    .select('id, escrow_id, amount, status, ledger_transaction_reference, currency')
    .eq('escrow_id', escrowId)
    .eq('is_deleted', false);
  if (chargebackError) {
    return { ok: false, notFound: false, message: errMessage(chargebackError, 'Failed to query chargebacks') };
  }

  const paymentRefs = (paymentIntents ?? []).map((pi: { id: string }) => `TXN-PAY-${pi.id}`);
  const settlementRefs = (settlementRequests ?? []).map((sr: { id: string }) => `TXN-STL-INSTR-${sr.id}`);
  const refundRefs = (refunds ?? []).flatMap((r: {
    id: string;
    funded_refund_amount?: number | string;
    commission_reversal_amount?: number | string;
    recovery_refund_amount?: number | string;
  }) => {
    const refs: string[] = [];
    if (Number(r.funded_refund_amount ?? 0) > 0) refs.push(`TXN-REFUND-${r.id}`);
    if (Number(r.recovery_refund_amount ?? 0) > 0) refs.push(`TXN-REFUND-RECOVERY-${r.id}`);
    if (Number(r.commission_reversal_amount ?? 0) > 0) refs.push(`TXN-REFUND-FEE-${r.id}`);
    return refs;
  });
  const recoveryRefs = recoveryReceipts
    .filter((r) => Boolean(r.ledger_transaction_reference))
    .map((r) => `TXN-RCV-${String(r.id)}`);
  const chargebackRefs = (chargebacks ?? [])
    .filter((c: { ledger_transaction_reference?: string | null }) => Boolean(c.ledger_transaction_reference))
    .map((c: { id: string }) => `TXN-CB-${c.id}`);
  const allRefs = [...new Set([...paymentRefs, ...settlementRefs, ...refundRefs, ...recoveryRefs, ...chargebackRefs])];

  let ledgerEntries: Record<string, unknown>[] = [];
  if (allRefs.length > 0) {
    const { data: leData, error: leError } = await supabase
      .schema('financial_schema').from('financial_ledger_entries')
      .select('*')
      .in('transaction_reference', allRefs)
      .eq('is_deleted', false);
    if (leError) {
      return { ok: false, notFound: false, message: errMessage(leError, 'Failed to query ledger entries') };
    }
    ledgerEntries = leData ?? [];
  }

  const position = buildEscrowPosition({
    escrow_amount: Number((escrow as unknown as { amount?: number | string }).amount ?? 0),
    paymentIntents: (paymentIntents ?? []) as unknown as PaymentIntentRecord[],
    settlementRequests: (settlementRequests ?? []) as unknown as SettlementRequestRecord[],
    refunds: (refunds ?? []) as unknown as ReconciliationRefundRecord[],
    chargebacks: (chargebacks ?? []) as unknown as ReconciliationChargebackRecord[],
  });

  const result = reconcileEscrow(
    escrowId,
    (paymentIntents ?? []) as unknown as PaymentIntentRecord[],
    ledgerEntries as unknown as FinancialLedgerEntryRecord[],
    (settlementRequests ?? []) as unknown as SettlementRequestRecord[],
    {
      refunds: (refunds ?? []) as unknown as ReconciliationRefundRecord[],
      recoveryObligations: (recoveryObligations ?? []) as unknown as ReconciliationRecoveryObligationRecord[],
      recoveryReceipts: recoveryReceipts as unknown as ReconciliationRecoveryReceiptRecord[],
      chargebacks: (chargebacks ?? []) as unknown as ReconciliationChargebackRecord[],
      position,
    },
  );

  return {
    ok: true,
    data: {
      escrow: escrow as unknown as LoadedEscrow,
      paymentIntents: paymentIntents ?? [],
      settlementRequests: settlementRequests ?? [],
      refunds: refunds ?? [],
      recoveryObligations: recoveryObligations ?? [],
      recoveryReceipts,
      chargebacks: chargebacks ?? [],
      ledgerEntries,
      result,
    },
  };
}

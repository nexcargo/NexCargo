// NexCargo C4-III — GET /api/reconciliation/:escrowId (On-Demand Reconciliation)
// Authorized by: HAO C4-III Authorization (2026-09-08)
// Authority: MOD-013 §6.3, MOD-005 §7.6 (Reconciliation Rule), C4 Readiness R11
// Scope: Compare internal financial records (payment intents, ledger entries, settlement requests)
//        against each other to detect alignment/mismatch.
//
// I-7 WS1: delegates to reconcileEscrow() so the route and unit-tested logic cannot drift,
// uses canonical TXN-PAY-/TXN-STL-INSTR- references, and scopes participant access to the
// escrow's own shipper/transporter. Governance (ADMIN/SUPER_ADMIN) retains full read.

import { NextRequest, NextResponse } from 'next/server';
import { assertApiAuthorization } from '@/lib/supabase/api-auth';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { createAdminClient } from '@/infrastructure/database/supabase';
import { buildEscrowPosition, reconcileEscrow } from '@/modules/mod-013-financial-infrastructure/domain/services/reconciliation-service';
import type { ReconciliationChargebackRecord, ReconciliationRecoveryObligationRecord, ReconciliationRecoveryReceiptRecord, ReconciliationRefundRecord } from '@/modules/mod-013-financial-infrastructure/domain/services/reconciliation-service';
import type { PaymentIntentRecord } from '@/modules/mod-005-escrow/infrastructure/repositories/payment-intent-repository';
import type { FinancialLedgerEntryRecord } from '@/modules/mod-013-financial-infrastructure/infrastructure/repositories/financial-ledger-repository';
import type { SettlementRequestRecord } from '@/modules/mod-013-financial-infrastructure/infrastructure/repositories/settlement-request-repository';

export async function GET(
  _request: NextRequest,
  { params }: { params: Promise<{ escrowId: string }> },
) {
  const correlationId = resolveCorrelationId(Object.fromEntries(_request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    // Require auth — participants may view only their own escrow; governance has full access.
    const auth = await assertApiAuthorization(_request, 'reconciliation_read', 'read');

    const { escrowId } = await params;

    if (!escrowId || typeof escrowId !== 'string') {
      return NextResponse.json(
        wrapInContractFramework({ error: 'escrowId is required', code: 'ERR_1001' }, correlationId),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const supabase = createAdminClient();

    const { data: escrow, error: escrowError } = await supabase
      .schema('financial_schema').from('escrow_records')
      .select('id, contract_id, amount')
      .eq('id', escrowId)
      .eq('is_deleted', false)
      .maybeSingle();

    if (escrowError) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Failed to query escrow', code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
    }
    if (!escrow) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Escrow not found', code: 'ERR_1004' }, correlationId),
        { status: 404, headers: { 'x-correlation-id': correlationId } },
      );
    }

    // Participant scoping: SHIPPER/TRANSPORTER only for escrows they belong to.
    if (auth.role !== 'ADMIN' && auth.role !== 'SUPER_ADMIN') {
      let shipperId: string | null = null;
      let transporterId: string | null = null;
      if (escrow.contract_id) {
        const { data: contract } = await supabase
          .schema('logistics_schema').from('contracts')
          .select('booking_id')
          .eq('id', escrow.contract_id)
          .eq('is_deleted', false)
          .maybeSingle();
        if (contract?.booking_id) {
          const { data: booking } = await supabase
            .schema('logistics_schema').from('bookings')
            .select('shipper_id, transporter_id')
            .eq('id', contract.booking_id)
            .eq('is_deleted', false)
            .maybeSingle();
          shipperId = booking?.shipper_id ?? null;
          transporterId = booking?.transporter_id ?? null;
        }
      }
      if (auth.userId !== shipperId && auth.userId !== transporterId) {
        throw new Error('FORBIDDEN: caller is not a participant of this escrow');
      }
    }

    // Fetch payment intents for this escrow
    const { data: paymentIntents, error: piError } = await supabase
      .schema('financial_schema').from('payment_intents')
      .select('*')
      .eq('escrow_id', escrowId)
      .eq('is_deleted', false);

    if (piError) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Failed to query payment intents', code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
    }

    // Fetch settlement requests for this escrow
    const { data: settlementRequests, error: srError } = await supabase
      .schema('financial_schema').from('settlement_requests')
      .select('*')
      .eq('escrow_id', escrowId)
      .eq('is_deleted', false);

    if (srError) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Failed to query settlement requests', code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
    }

    // I-7 WS2: refunds, recovery obligations/receipts and chargebacks are part of
    // the financial position and must be reconciled, not ignored.
    const { data: refunds, error: refundError } = await supabase
      .schema('financial_schema').from('refund_instructions')
      .select('id, escrow_id, amount, funded_refund_amount, commission_reversal_amount, recovery_refund_amount, status, accounting_status, ledger_transaction_reference, currency')
      .eq('escrow_id', escrowId)
      .eq('is_deleted', false);

    if (refundError) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Failed to query refunds', code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const { data: recoveryObligations, error: obligationError } = await supabase
      .schema('financial_schema').from('recovery_obligations')
      .select('id, escrow_id, amount, recovered_amount, status, currency')
      .eq('escrow_id', escrowId)
      .eq('is_deleted', false);

    if (obligationError) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Failed to query recovery obligations', code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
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
        return NextResponse.json(
          wrapInContractFramework({ error: 'Failed to query recovery receipts', code: 'ERR_1000' }, correlationId),
          { status: 500, headers: { 'x-correlation-id': correlationId } },
        );
      }
      recoveryReceipts = receiptData ?? [];
    }

    const { data: chargebacks, error: chargebackError } = await supabase
      .schema('financial_schema').from('chargeback_cases')
      .select('id, escrow_id, amount, status, ledger_transaction_reference, currency')
      .eq('escrow_id', escrowId)
      .eq('is_deleted', false);

    if (chargebackError) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Failed to query chargebacks', code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
    }

    // Canonical references written by the authoritative RPCs.
    const paymentRefs = (paymentIntents ?? []).map((pi: { id: string }) => `TXN-PAY-${pi.id}`);
    const settlementRefs = (settlementRequests ?? []).map((sr: { id: string }) => `TXN-STL-INSTR-${sr.id}`);
    const refundRefs = (refunds ?? []).flatMap((r: { id: string; funded_refund_amount?: number | string; commission_reversal_amount?: number | string; recovery_refund_amount?: number | string }) => {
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
        return NextResponse.json(
          wrapInContractFramework({ error: 'Failed to query ledger entries', code: 'ERR_1000' }, correlationId),
          { status: 500, headers: { 'x-correlation-id': correlationId } },
        );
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

    return NextResponse.json(
      wrapInContractFramework(result, correlationId),
      { status: 200, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    if (error instanceof Error && error.message === 'UNAUTHORIZED') {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Unauthorized', code: 'ERR_1003' }, correlationId),
        { status: 401, headers: { 'x-correlation-id': correlationId } },
      );
    }
    if (error instanceof Error && error.message.startsWith('FORBIDDEN')) {
      return NextResponse.json(
        wrapInContractFramework({ error: error.message, code: 'ERR_1004' }, correlationId),
        { status: 403, headers: { 'x-correlation-id': correlationId } },
      );
    }
    return NextResponse.json(
      wrapInContractFramework(null, correlationId),
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

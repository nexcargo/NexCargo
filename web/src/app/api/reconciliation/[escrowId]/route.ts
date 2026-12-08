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
import { loadReconciliationInputs } from '@/modules/mod-013-financial-infrastructure/domain/services/reconciliation-input-service';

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

    // I-7 WS3: one shared read path feeds both this route and the controlled
    // reconciliation runner, so the two cannot drift.
    const loaded = await loadReconciliationInputs(supabase, escrowId);
    if (!loaded.ok) {
      if (loaded.notFound) {
        return NextResponse.json(
          wrapInContractFramework({ error: 'Escrow not found', code: 'ERR_1004' }, correlationId),
          { status: 404, headers: { 'x-correlation-id': correlationId } },
        );
      }
      return NextResponse.json(
        wrapInContractFramework({ error: loaded.message, code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
    }

    return NextResponse.json(
      wrapInContractFramework(loaded.data.result, correlationId),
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

// NexCargo I-7 WS3 — POST /api/recovery/:obligationId/receipts
//
// Records externally evidenced recovery against an existing obligation.
//
// The authoritative RPC public.record_recovery_receipt() is service_role-only and
// writes the recovery ledger pair. This route therefore:
//   1. requires an authenticated ADMIN/SUPER_ADMIN at the HTTP edge, then
//   2. calls the RPC with the service-role client, which is the only allowed caller.
// It never invents evidence: external_reference and evidence_type are required.

import { NextRequest, NextResponse } from 'next/server';
import { assertApiAuthorization } from '@/lib/supabase/api-auth';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { createAdminClient } from '@/infrastructure/database/supabase';

const EVIDENCE_TYPES = ['BANK_STATEMENT', 'PROVIDER_STATEMENT', 'MANUAL_REVIEW'];

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ obligationId: string }> },
): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'recovery', 'recovery_record');
    const { obligationId } = await params;

    let body: {
      amount?: number;
      externalReference?: string;
      evidenceType?: string;
      receivedAt?: string;
    } = {};
    try {
      body = (await request.json()) as typeof body;
    } catch {
      body = {};
    }

    const amount = Number(body.amount);
    const evidenceType = (body.evidenceType ?? '').toUpperCase();
    if (
      !obligationId ||
      !Number.isFinite(amount) || amount <= 0 ||
      !body.externalReference?.trim() ||
      !EVIDENCE_TYPES.includes(evidenceType)
    ) {
      return NextResponse.json(
        wrapInContractFramework(
          {
            error: `amount, externalReference and evidenceType (${EVIDENCE_TYPES.join(', ')}) are required`,
            code: 'ERR_1001',
          },
          correlationId,
        ),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const supabase = createAdminClient();
    const { data, error } = await supabase.rpc('record_recovery_receipt', {
      p_obligation_id: obligationId,
      p_amount: amount,
      p_external_reference: body.externalReference.trim(),
      p_evidence_type: evidenceType,
      p_received_at: body.receivedAt ?? null,
      p_correlation_id: correlationId,
    });

    if (error) {
      return NextResponse.json(
        wrapInContractFramework({ error: error.message, code: 'ERR_1004' }, correlationId),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }
    return NextResponse.json(wrapInContractFramework(data, correlationId), {
      status: 200,
      headers: { 'x-correlation-id': correlationId },
    });
  } catch (error) {
    if (error instanceof Error && error.message === 'UNAUTHORIZED') {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Unauthorized', code: 'ERR_1003' }, correlationId),
        { status: 401, headers: { 'x-correlation-id': correlationId } },
      );
    }
    return NextResponse.json(
      wrapInContractFramework(
        { error: error instanceof Error ? error.message : 'Forbidden', code: 'ERR_1004' },
        correlationId,
      ),
      { status: 403, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

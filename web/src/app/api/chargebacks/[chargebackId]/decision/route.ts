// NexCargo I-7 WS3 — POST /api/chargebacks/:chargebackId/decision
//
// Governance-only chargeback adjudication. The RPC still enforces ADMIN/
// SUPER_ADMIN and validates the transition; this route adds the same boundary
// at the HTTP edge. MODERATOR is excluded at both layers.

import { NextRequest, NextResponse } from 'next/server';
import { assertApiAuthorization } from '@/lib/supabase/api-auth';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { createClient } from '@/lib/supabase/server';

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ chargebackId: string }> },
): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'chargebacks', 'chargeback_decide');
    const { chargebackId } = await params;

    let body: { decision?: string; resolutionSummary?: string } = {};
    try {
      body = (await request.json()) as typeof body;
    } catch {
      body = {};
    }
    if (!chargebackId || !body.decision || !body.resolutionSummary) {
      return NextResponse.json(
        wrapInContractFramework(
          { error: 'chargebackId, decision and resolutionSummary are required', code: 'ERR_1001' },
          correlationId,
        ),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc('decide_chargeback', {
      p_chargeback_id: chargebackId,
      p_decision: body.decision,
      p_resolution_summary: body.resolutionSummary,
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

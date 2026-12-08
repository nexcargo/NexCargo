// NexCargo I-7 WS3 — POST /api/reconciliation/exceptions/:exceptionId/resolve
//
// Governance-only resolution of a persisted reconciliation exception. The RPC
// public.resolve_reconciliation_exception() enforces ADMIN/SUPER_ADMIN and
// requires a resolution note; this route mirrors that boundary at the edge.

import { NextRequest, NextResponse } from 'next/server';
import { assertApiAuthorization } from '@/lib/supabase/api-auth';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { createClient } from '@/lib/supabase/server';

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ exceptionId: string }> },
): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'reconciliation_exceptions', 'reconciliation_resolve');
    const { exceptionId } = await params;

    let body: { resolutionNote?: string } = {};
    try {
      body = (await request.json()) as typeof body;
    } catch {
      body = {};
    }
    if (!exceptionId || !body.resolutionNote?.trim()) {
      return NextResponse.json(
        wrapInContractFramework(
          { error: 'exceptionId and resolutionNote are required', code: 'ERR_1001' },
          correlationId,
        ),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc('resolve_reconciliation_exception', {
      p_exception_id: exceptionId,
      p_resolution_note: body.resolutionNote.trim(),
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

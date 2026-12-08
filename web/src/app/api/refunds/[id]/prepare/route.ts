// NexCargo I-7.4.2 — POST /api/refunds/[id]/prepare
// ADMIN/SUPER_ADMIN financial authority only. Prepares a durable outbound refund
// instruction (PREPARED) without moving funds or calling a provider.
// The RPC re-checks the database role, so this guard is defence in depth.

import { NextRequest, NextResponse } from 'next/server';
import { ValidationError } from '@/shared/errors/app-errors';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { RefundExecutionService } from '@/infrastructure/services/refund-execution-service';

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'refund_prepare', 'refund_prepare');

    const { id } = await params;
    if (!UUID_PATTERN.test(id)) throw new ValidationError('refundId must be a valid UUID');

    const body = (await request.json()) as Record<string, unknown>;
    const provider = typeof body.provider === 'string' ? body.provider.trim() : '';
    if (!provider || provider.length > 50) {
      throw new ValidationError('provider must be 1..50 characters');
    }

    const service = new RefundExecutionService();
    const result = await service.prepare({
      refundId: id,
      provider,
      correlationId: UUID_PATTERN.test(correlationId) ? correlationId : undefined,
    });

    return NextResponse.json(
      wrapInContractFramework(result, correlationId),
      { status: result.success ? 201 : 400, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    if (error instanceof ValidationError) {
      return NextResponse.json({ error: error.message }, { status: 400 });
    }
    return NextResponse.json(
      { error: 'Internal server error', details: (error as Error).message },
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

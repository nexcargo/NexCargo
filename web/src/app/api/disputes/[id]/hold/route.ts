// NexCargo C4-III / I-7.3.1 — POST /api/disputes/[escrowId]/hold (Dispute Hold Trigger)
// Authority: MOD-005 §4.4 (DisputeRecord), §5.1 (Escrow Lifecycle with DISPUTE_HOLD path)
//            C4 Readiness AC-008 (Dispute triggers hold)
//            PROMPT 0 v1.3 §PERMISSION RULES (Moderator: investigation only, no financial edits)
// Scope: Minimal dispute/hold signal interface. Does NOT own MOD-015 dispute workflow.
//        Validates escrow is in FUNDS_LOCKED, enforces DISPUTE_HOLD transition.
//
// I-7.3.1: the transition now runs inside public.raise_dispute_hold() under the caller's
// session, with database-enforced participant ownership, MODERATOR exclusion, version
// locking and the escrow audit trigger. The previous service-role direct UPDATE is gone.

import { NextRequest, NextResponse } from 'next/server';
import { ValidationError } from '@/shared/errors/app-errors';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { createClient } from '@/lib/supabase/server';

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    // SHIPPER or TRANSPORTER can raise a dispute on their own escrow; ADMIN/SUPER_ADMIN any.
    // MODERATOR is excluded by the `create` action and again by the database RPC.
    await assertApiAuthorization(request, 'disputes', 'create');

    const { id: escrowId } = await params;
    if (!escrowId || typeof escrowId !== 'string') {
      throw new ValidationError('escrowId is required');
    }
    if (!UUID_PATTERN.test(escrowId)) {
      throw new ValidationError('escrowId must be a valid UUID');
    }

    const body = await request.json();
    const reason = String(body?.reason ?? '');

    if (reason.trim().length < 3) {
      throw new ValidationError('Dispute reason must be at least 3 characters');
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc('raise_dispute_hold', {
      p_escrow_id: escrowId,
      p_reason: reason.trim(),
      p_correlation_id: UUID_PATTERN.test(correlationId) ? correlationId : null,
    });

    if (error) {
      const message = error.message ?? '';
      if (message.includes('UNAUTHORIZED')) {
        return NextResponse.json(
          wrapInContractFramework({ error: 'Unauthorized', code: 'ERR_1003' }, correlationId),
          { status: 401, headers: { 'x-correlation-id': correlationId } },
        );
      }
      if (message.includes('ACCESS_DENIED') || message.includes('FORBIDDEN')) {
        return NextResponse.json(
          wrapInContractFramework({ error: 'Escrow not found', code: 'ERR_1002' }, correlationId),
          { status: 404, headers: { 'x-correlation-id': correlationId } },
        );
      }
      if (message.includes('VERSION_CONFLICT')) {
        return NextResponse.json(
          wrapInContractFramework({ error: 'Escrow changed concurrently; retry required', code: 'ERR_1005' }, correlationId),
          { status: 409, headers: { 'x-correlation-id': correlationId } },
        );
      }
      if (message.includes('INVALID_REASON')) {
        return NextResponse.json(
          wrapInContractFramework({ error: 'Dispute reason must be at least 3 characters', code: 'ERR_1001' }, correlationId),
          { status: 400, headers: { 'x-correlation-id': correlationId } },
        );
      }
      if (message.includes('INVALID_TRANSITION')) {
        return NextResponse.json(
          wrapInContractFramework(
            { error: 'Cannot initiate dispute hold: escrow is not in FUNDS_LOCKED', code: 'ERR_1002' },
            correlationId,
          ),
          { status: 400, headers: { 'x-correlation-id': correlationId } },
        );
      }
      return NextResponse.json(
        wrapInContractFramework({ error: 'Failed to apply dispute hold', code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const result = (data ?? {}) as Record<string, unknown>;

    return NextResponse.json(
      wrapInContractFramework({
        escrowId,
        previousState: result.escrow_state_from ?? 'FUNDS_LOCKED',
        newState: result.escrow_state_to ?? 'DISPUTE_HOLD',
        reason,
        fundsMoved: false,
        message: 'Dispute hold applied — all release transitions now blocked until resolution',
      }, correlationId),
      { status: 200, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) {
      return denial;
    }
    if (error instanceof ValidationError) {
      return NextResponse.json(
        wrapInContractFramework({ error: error.message, code: error.code }, correlationId),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }
    return NextResponse.json(
      wrapInContractFramework(null, correlationId),
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

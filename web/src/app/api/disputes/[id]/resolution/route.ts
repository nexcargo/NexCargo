// NexCargo C4-III / I-7.3.1 — POST /api/disputes/[escrowId]/resolution
// Authority: MOD-005 §4.4, §5.1 (DISPUTE_HOLD → release transitions)
//            MOD-015 §4.2, §5.2, §7.3 (separation of authority)
//            PROMPT 0 v1.3 §PERMISSION RULES (Moderator: investigation only, no financial edits)
// Scope: Accept an authorised resolution outcome and enforce the DISPUTE_HOLD transition.
//        Does NOT perform investigation or moderation — those are MOD-015 responsibilities.
//
// I-7.3.1: this handler no longer writes escrow_records with the service-role client. It calls
// public.resolve_dispute_financial_outcome() under the caller's own session so identity,
// ADMIN/SUPER_ADMIN authority, state, version and decision attribution are enforced in the
// database. MODERATOR is denied there even if the API layer were bypassed.

import { NextRequest, NextResponse } from 'next/server';
import { ValidationError } from '@/shared/errors/app-errors';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { createClient } from '@/lib/supabase/server';

const VALID_OUTCOMES = ['RELEASE_TO_TRANSPORTER', 'REFUND_TO_SHIPPER', 'SPLIT_SETTLEMENT'];
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function parseOptionalAmount(value: unknown, field: string): number | null {
  if (value === undefined || value === null || value === '') return null;
  const amount = Number(value);
  if (!Number.isFinite(amount) || amount < 0) {
    throw new ValidationError(`${field} must be a non-negative number`);
  }
  return amount;
}

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    // Financial decision action — ADMIN/SUPER_ADMIN only. MODERATOR holds `disputes`
    // + `update` for operational case handling but not `resolve`.
    const authCtx = await assertApiAuthorization(request, 'disputes', 'resolve');

    const { id: escrowId } = await params;
    if (!escrowId || typeof escrowId !== 'string') {
      throw new ValidationError('escrowId is required');
    }
    if (!UUID_PATTERN.test(escrowId)) {
      throw new ValidationError('escrowId must be a valid UUID');
    }

    const body = await request.json();
    const outcome = String(body?.outcome ?? '');
    const resolutionSummary =
      typeof body?.resolutionSummary === 'string' ? body.resolutionSummary.trim() : null;

    // I-7 WS2 / D8: SPLIT_SETTLEMENT requires explicit, non-negative allocations.
    const refundAmount = parseOptionalAmount(body?.refundAmount, 'refundAmount');
    const settlementAmount = parseOptionalAmount(body?.settlementAmount, 'settlementAmount');

    if (!VALID_OUTCOMES.includes(outcome)) {
      throw new ValidationError(
        `Invalid outcome: ${outcome}. Allowed: ${VALID_OUTCOMES.join(', ')}`,
      );
    }
    if (outcome === 'SPLIT_SETTLEMENT' && (refundAmount === null || settlementAmount === null)) {
      throw new ValidationError(
        'SPLIT_SETTLEMENT requires both refundAmount and settlementAmount',
      );
    }

    // Caller-scoped client: the RPC receives the real user JWT, never service_role.
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('resolve_dispute_financial_outcome', {
      p_escrow_id: escrowId,
      p_outcome: outcome,
      p_resolution_summary: resolutionSummary,
      p_correlation_id: UUID_PATTERN.test(correlationId) ? correlationId : null,
      p_refund_amount: refundAmount,
      p_settlement_amount: settlementAmount,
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
          wrapInContractFramework(
            { error: 'Forbidden: dispute financial outcomes require ADMIN or SUPER_ADMIN', code: 'ERR_1004' },
            correlationId,
          ),
          { status: 403, headers: { 'x-correlation-id': correlationId } },
        );
      }
      if (message.includes('ESCROW_NOT_FOUND')) {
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
      if (
        message.includes('INVALID_OUTCOME') ||
        message.includes('ESCROW_NOT_IN_DISPUTE_HOLD') ||
        message.includes('INVALID_TARGET_STATE') ||
        message.includes('EXPLICIT_ALLOCATION_REQUIRED') ||
        message.includes('INVALID_ALLOCATION') ||
        message.includes('ALLOCATION_MISMATCH')
      ) {
        return NextResponse.json(
          wrapInContractFramework({ error: message.split(':')[0], code: 'ERR_1002' }, correlationId),
          { status: 400, headers: { 'x-correlation-id': correlationId } },
        );
      }
      return NextResponse.json(
        wrapInContractFramework({ error: 'Failed to apply dispute resolution', code: 'ERR_1000' }, correlationId),
        { status: 500, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const result = (data ?? {}) as Record<string, unknown>;

    return NextResponse.json(
      wrapInContractFramework({
        escrowId,
        previousState: result.escrow_state_from ?? 'DISPUTE_HOLD',
        newState: result.escrow_state_to ?? null,
        resolutionOutcome: outcome,
        decisionMakerId: authCtx.userId,
        releaseAuthorised: true,
        settlementInstructionRequired: Number(result.settlement_amount ?? settlementAmount ?? 0) > 0,
        refundInstructionRequired: Number(result.refund_amount ?? refundAmount ?? 0) > 0,
        refundAmount: result.refund_amount ?? refundAmount ?? 0,
        settlementAmount: result.settlement_amount ?? settlementAmount ?? 0,
        heldBalanceAtDecision: result.held_balance_at_decision ?? null,
        fundsMoved: false,
        externalExecution: 'AUTHORISED_PAYMENT_PROVIDER_ONLY',
        message:
          'Dispute financial decision recorded. The escrow remains in DISPUTE_HOLD; a settlement ' +
          'instruction must be issued and externally confirmed by the authorised bank/payment provider ' +
          'before any funds are treated as released.',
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

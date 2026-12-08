// NexCargo I-7.4.1 — /api/refunds
// Authority: MOD-005 §4.4, MOD-013 §4.6, PROMPT 0 v1.3 §PERMISSION RULES.
//
// POST records a refund REQUEST only. No provider call, no ledger movement, no escrow change.
// Authorization and rejection are separate ADMIN/SUPER_ADMIN endpoints.
// GET lists refund records the caller may see; row visibility is enforced by RLS.

import { NextRequest, NextResponse } from 'next/server';
import { ValidationError } from '@/shared/errors/app-errors';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { createClient } from '@/lib/supabase/server';
import {
  RefundAuthorizationService,
  FORBIDDEN_CLIENT_REFUND_FIELDS,
} from '@/infrastructure/services/refund-authorization-service';

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function invalid(message: string): NextResponse {
  return NextResponse.json({ error: message }, { status: 400 });
}

export async function POST(request: NextRequest): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'refund_request', 'refund_request');

    const body = (await request.json()) as Record<string, unknown>;

    const forbidden = FORBIDDEN_CLIENT_REFUND_FIELDS.filter((field) => field in body);
    if (forbidden.length > 0) {
      throw new ValidationError(
        `Client may not supply authority or execution fields: ${forbidden.join(', ')}`,
      );
    }

    const escrowId = typeof body.escrowId === 'string' ? body.escrowId : '';
    const paymentIntentId = typeof body.paymentIntentId === 'string' ? body.paymentIntentId : '';
    const recipientId = typeof body.recipientId === 'string' ? body.recipientId : '';
    const idempotencyKey = typeof body.idempotencyKey === 'string' ? body.idempotencyKey : '';
    const refundType = typeof body.refundType === 'string' ? body.refundType.toUpperCase() : '';
    const amount = typeof body.amount === 'number' ? body.amount : NaN;
    const disputeId = typeof body.disputeId === 'string' ? body.disputeId : null;

    if (!UUID_PATTERN.test(escrowId)) throw new ValidationError('escrowId must be a valid UUID');
    if (!UUID_PATTERN.test(paymentIntentId)) throw new ValidationError('paymentIntentId must be a valid UUID');
    if (!UUID_PATTERN.test(recipientId)) throw new ValidationError('recipientId must be a valid UUID');
    if (disputeId && !UUID_PATTERN.test(disputeId)) throw new ValidationError('disputeId must be a valid UUID');
    if (refundType !== 'FULL' && refundType !== 'PARTIAL') {
      throw new ValidationError('refundType must be FULL or PARTIAL');
    }
    if (!(amount > 0)) throw new ValidationError('amount must be a positive number');
    if (!idempotencyKey || idempotencyKey.trim() === '' || idempotencyKey.length > 128) {
      throw new ValidationError('idempotencyKey of 1..128 characters is required');
    }

    const service = new RefundAuthorizationService();
    const result = await service.createRequest({
      escrowId,
      paymentIntentId,
      refundType,
      amount,
      recipientId,
      idempotencyKey,
      disputeId,
      correlationId: UUID_PATTERN.test(correlationId) ? correlationId : undefined,
    });

    return NextResponse.json(
      wrapInContractFramework(result, correlationId),
      { status: result.success ? 201 : 400, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    if (error instanceof ValidationError) return invalid(error.message);
    return NextResponse.json(
      { error: 'Internal server error', details: (error as Error).message },
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

export async function GET(request: NextRequest): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'refund_read', 'refund_read');

    const escrowId = new URL(request.url).searchParams.get('escrowId');
    if (escrowId && !UUID_PATTERN.test(escrowId)) {
      throw new ValidationError('escrowId must be a valid UUID');
    }

    const supabase = await createClient();
    let query = supabase
      .schema('financial_schema')
      .from('refund_instructions')
      .select(
        'id, refund_reference, escrow_id, payment_intent_id, dispute_id, refund_type, amount, currency, recipient_id, status, authorized_by, authorized_at, rejected_by, rejected_at, rejection_reason, external_execution_reference, external_confirmation_status, confirmed_at, created_by, created_at, updated_at, version',
      )
      .eq('is_deleted', false)
      .order('created_at', { ascending: false });

    if (escrowId) query = query.eq('escrow_id', escrowId);

    const { data, error } = await query;
    if (error) {
      return NextResponse.json(
        { error: 'Unable to read refund records', details: error.message },
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    return NextResponse.json(
      wrapInContractFramework({ refunds: data ?? [] }, correlationId),
      { status: 200, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    if (error instanceof ValidationError) return invalid(error.message);
    return NextResponse.json(
      { error: 'Internal server error', details: (error as Error).message },
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

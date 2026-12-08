// NexCargo I-7 WS3 — GET/POST /api/financial-operations
//
// GET  : governance-tier operational summary (readiness, open exceptions,
//        chargebacks, recovery obligations, exhausted attempts).
// POST : run the controlled financial processor once.
//
// Security: ADMIN/SUPER_ADMIN only. The processor writes with service_role and
// invokes sandbox adapters only; live provider execution is hard-disabled.

import { NextRequest, NextResponse } from 'next/server';
import { assertApiAuthorization } from '@/lib/supabase/api-auth';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { createAdminClient } from '@/infrastructure/database/supabase';
import { getProviderConfig, getProviderReadiness } from '@/infrastructure/payment-providers/provider-config';
import { financialProcessor } from '@/infrastructure/services/financial-processor-service';

function errorResponse(error: unknown, correlationId: string): NextResponse {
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

export async function GET(request: NextRequest): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'financial_operations', 'financial_process');
    const supabase = createAdminClient();

    const [exceptions, chargebacks, obligations, settlements, refunds] = await Promise.all([
      supabase.schema('financial_schema').from('reconciliation_exceptions')
        .select('id, escrow_id, exception_type, severity, status, fingerprint, detected_at, last_detected_at')
        .eq('is_deleted', false).eq('status', 'OPEN')
        .order('detected_at', { ascending: false }).limit(100),
      supabase.schema('financial_schema').from('chargeback_cases')
        .select('id, escrow_id, amount, currency, status, created_at')
        .eq('is_deleted', false).order('created_at', { ascending: false }).limit(100),
      supabase.schema('financial_schema').from('recovery_obligations')
        .select('id, obligation_reference, escrow_id, amount, recovered_amount, currency, status')
        .eq('is_deleted', false).order('created_at', { ascending: false }).limit(100),
      supabase.schema('financial_schema').from('settlement_requests')
        .select('id, escrow_id, approval_status, submission_status, submission_attempts, max_submission_attempts, last_submission_error')
        .eq('is_deleted', false).in('submission_status', ['FAILED', 'EXHAUSTED']).limit(100),
      supabase.schema('financial_schema').from('refund_outbound_instructions')
        .select('id, instruction_reference, provider, status, attempts, max_attempts, last_error')
        .eq('is_deleted', false).in('status', ['PREPARED', 'FAILED']).eq('attempts', 5).limit(100),
    ]);

    return NextResponse.json(
      wrapInContractFramework(
        {
          asOf: new Date().toISOString(),
          liveExecutionAuthorized: getProviderConfig().liveExecutionAuthorized,
          providers: getProviderReadiness(),
          openReconciliationExceptions: exceptions.data ?? [],
          chargebacks: chargebacks.data ?? [],
          recoveryObligations: obligations.data ?? [],
          failedSettlements: settlements.data ?? [],
          exhaustedRefunds: refunds.data ?? [],
          errors: [exceptions, chargebacks, obligations, settlements, refunds]
            .map((r) => r.error?.message).filter(Boolean),
        },
        correlationId,
      ),
      { status: 200, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    return errorResponse(error, correlationId);
  }
}

export async function POST(request: NextRequest): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'financial_operations', 'financial_process');

    let body: { limit?: number; escrowIds?: string[] } = {};
    try {
      body = (await request.json()) as typeof body;
    } catch {
      body = {};
    }

    const report = await financialProcessor.run({
      limit: body.limit,
      escrowIds: Array.isArray(body.escrowIds) ? body.escrowIds : undefined,
      correlationId,
    });

    return NextResponse.json(
      wrapInContractFramework(report, correlationId),
      { status: 200, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    return errorResponse(error, correlationId);
  }
}

// NexCargo I-7 WS3 - GET /api/providers/readiness
// Authority: I-7 WS3 provider configuration readiness.
//
// Reports an honest classification per channel. A generic sandbox adapter is
// never reported as live, configured-and-verified, or production-ready.

import { NextRequest, NextResponse } from 'next/server';
import { assertApiAuthorization } from '@/lib/supabase/api-auth';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { getProviderReadiness } from '@/infrastructure/payment-providers/provider-config';

const REQUIRED_CHANNELS = ['M-Pesa', 'e-Mola', 'mKesh', 'Bank transfer', 'Visa', 'Mastercard'] as const;

export async function GET(request: NextRequest): Promise<NextResponse> {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    await assertApiAuthorization(request, 'provider_readiness', 'provider_readiness_read');

    const providers = getProviderReadiness();
    const channels = REQUIRED_CHANNELS.map((channel) => {
      const provider = providers.find((entry) => entry.channels.includes(channel));
      return {
        channel,
        provider: provider?.id ?? null,
        classification: provider?.classification ?? 'SANDBOX_ONLY',
        sandboxAvailable: provider?.sandboxAvailable ?? false,
        credentialsPresent: provider?.credentialsPresent ?? false,
        integrationVerified: provider?.integrationVerified ?? false,
        liveExecutionAuthorized: provider?.liveExecutionAuthorized ?? false,
        productionReady: provider?.productionReady ?? false,
        reasons: provider?.reasons ?? ['No provider entry registered'],
      };
    });

    return NextResponse.json(
      wrapInContractFramework(
        {
          asOf: new Date().toISOString(),
          note: 'Sandbox availability does not imply a live provider integration.',
          channels,
          providers,
        },
        correlationId,
      ),
      { status: 200, headers: { 'x-correlation-id': correlationId } },
    );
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

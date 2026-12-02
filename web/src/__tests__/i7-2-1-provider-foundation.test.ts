// I-7.2.1 — Provider integration foundation tests
// Covers: durable webhook event migration invariants, server-only provider
// configuration, corrected initiation failure semantics, and legacy webhook
// false-success removal. Live database behaviour is verified separately.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it, vi, beforeEach } from 'vitest';

const mocks = vi.hoisted(() => ({
  verifyForPaymentInitiation: vi.fn(),
  rpc: vi.fn(),
  getProvider: vi.fn(),
}));

vi.mock('@/infrastructure/database/supabase', () => ({
  createAdminClient: vi.fn(),
}));

vi.mock('@/infrastructure/services/escrow-service', () => ({
  EscrowService: class {
    verifyForPaymentInitiation = mocks.verifyForPaymentInitiation;
  },
}));

vi.mock('@/infrastructure/payment-providers', () => ({
  paymentProviderRegistry: { get: mocks.getProvider },
}));

vi.mock('@/lib/supabase/server', () => ({
  createClient: vi.fn(async () => ({ rpc: mocks.rpc })),
}));

import { PaymentInitiationService } from '@/infrastructure/services/payment-initiation-service';
import {
  buildSafeProviderPayload,
  deriveProviderId,
} from '@/infrastructure/payments/provider-webhook-event-store';
import {
  LIVE_PROVIDER_EXECUTION_AUTHORIZED,
  loadProviderConfig,
  readProviderCredentials,
} from '@/infrastructure/payment-providers/provider-config';

const migration = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/085_i721_provider_webhook_foundation.sql'),
  'utf8',
);

const legacyRoute = readFileSync(
  resolve(process.cwd(), 'src/app/api/webhooks/mpesa/route.ts'),
  'utf8',
);

const unifiedRoute = readFileSync(
  resolve(process.cwd(), 'src/app/api/webhooks/payment/route.ts'),
  'utf8',
);

describe('Migration 085 — durable provider webhook event store', () => {
  it('creates the event table with a provider-scoped uniqueness constraint', () => {
    expect(migration).toContain('CREATE TABLE financial_schema.provider_webhook_events');
    expect(migration).toContain('UNIQUE (provider, provider_event_id)');
    expect(migration).toContain('provider_webhook_events_provider_event_key');
  });

  it('enables RLS with no policies and revokes direct table access', () => {
    expect(migration).toContain(
      'ALTER TABLE financial_schema.provider_webhook_events ENABLE ROW LEVEL SECURITY',
    );
    expect(migration).toContain(
      'REVOKE ALL ON TABLE financial_schema.provider_webhook_events FROM anon',
    );
    expect(migration).toContain(
      'REVOKE ALL ON TABLE financial_schema.provider_webhook_events FROM authenticated',
    );
    expect(migration).toContain(
      'REVOKE ALL ON TABLE financial_schema.provider_webhook_events FROM service_role',
    );
    expect(migration).toContain('must have no RLS policies');
  });

  it('bounds attempts and payload size, and constrains processing states', () => {
    expect(migration).toContain("status IN ('RECEIVED', 'PROCESSING', 'PROCESSED', 'FAILED', 'IGNORED')");
    expect(migration).toContain('max_attempts BETWEEN 1 AND 20');
    expect(migration).toContain('octet_length(payload::text) <= 16384');
  });

  it('claims work atomically with SKIP LOCKED and bounded attempts', () => {
    expect(migration).toContain('FOR UPDATE SKIP LOCKED');
    expect(migration).toContain('e.attempts < e.max_attempts');
    expect(migration).toContain("e.status IN ('RECEIVED', 'FAILED')");
  });

  it('bounds crash-recovery reclaim attempts too', () => {
    const reclaim = migration.slice(
      migration.indexOf("OR (e.status = 'PROCESSING'"),
      migration.indexOf('ORDER BY e.next_attempt_at'),
    );
    expect(reclaim).toContain('e.attempts < e.max_attempts');
  });

  it('pins search_path away from the writable public schema and guards callers', () => {
    expect(migration).toContain("SET search_path TO 'pg_catalog', 'pg_temp'");
    expect(migration).not.toContain("SET search_path TO 'pg_catalog', 'public'");
    expect(migration.match(/auth\.role\(\) IS DISTINCT FROM 'service_role'/g)).toHaveLength(3);
  });

  it('recovers interrupted processing after a stall timeout', () => {
    expect(migration).toContain("e.status = 'PROCESSING'");
    expect(migration).toContain('e.claimed_at < now() - make_interval(secs => v_stall)');
  });

  it('prevents a stale worker from completing a reclaimed event', () => {
    expect(migration).toContain('WEBHOOK_EVENT_CLAIM_MISMATCH');
    expect(migration).toContain('v_row.claimed_by IS DISTINCT FROM v_worker');
  });

  it('grants the three functions to service_role only', () => {
    expect(migration).toContain(
      'GRANT EXECUTE ON FUNCTION public.ingest_provider_webhook_event(VARCHAR, VARCHAR, VARCHAR, VARCHAR, JSONB, UUID) TO service_role',
    );
    expect(migration).toContain(
      'GRANT EXECUTE ON FUNCTION public.claim_provider_webhook_event(VARCHAR, UUID, INTEGER) TO service_role',
    );
    expect(migration).toContain(
      'GRANT EXECUTE ON FUNCTION public.complete_provider_webhook_event(UUID, VARCHAR, VARCHAR, TEXT, TIMESTAMPTZ) TO service_role',
    );
    expect(migration).not.toContain(
      'GRANT EXECUTE ON FUNCTION public.ingest_provider_webhook_event(VARCHAR, VARCHAR, VARCHAR, VARCHAR, JSONB, UUID) TO authenticated',
    );
  });

  it('never redefines an I-6 or I-7.1 function', () => {
    for (const fn of [
      'confirm_payment_via_webhook',
      'initiate_payment_intent',
      'get_escrow_with_details',
      'update_platform_fee_config',
      'execute_settlement',
      'approve_settlement',
      'create_settlement_request',
    ]) {
      expect(migration).not.toContain(`CREATE OR REPLACE FUNCTION public.${fn}`);
    }
    expect(migration).toContain('CONTRACT_NOT_COMPLETED');
    expect(migration).toContain('RELEASE_ELIGIBLE');
  });

  it('asserts post-state security properties', () => {
    expect(migration).toContain('confirm_payment_via_webhook grants changed');
    expect(migration).toContain('provider_webhook_events must have no RLS policies');
    expect(migration).toContain('existing financial RLS is not enabled');
  });
});

describe('Server-only provider configuration', () => {
  it('defaults to sandbox with live execution hard-disabled', () => {
    const config = loadProviderConfig({});
    expect(config.effectiveMode).toBe('sandbox');
    expect(config.liveExecutionAuthorized).toBe(false);
    expect(LIVE_PROVIDER_EXECUTION_AUTHORIZED).toBe(false);
    expect(config.providers).toHaveLength(6);
    expect(config.providers.every((p) => p.mode === 'sandbox')).toBe(true);
  });

  it('does not enable live mode when requested', () => {
    const config = loadProviderConfig({ PAYMENT_PROVIDER_MODE: 'live' });
    expect(config.requestedMode).toBe('live');
    expect(config.effectiveMode).toBe('sandbox');
    expect(config.providers.every((p) => p.mode === 'sandbox')).toBe(true);
    expect(config.warnings.join(' ')).toMatch(/not authorized/i);
  });

  it('does not enable a per-provider live override', () => {
    const config = loadProviderConfig({
      PAYMENT_PROVIDER_MODE: 'sandbox',
      MPESA_MODE: 'live',
    });
    expect(config.providers.find((p) => p.id === 'MPESA')?.mode).toBe('sandbox');
  });

  it('falls back to sandbox on an unrecognised mode', () => {
    const config = loadProviderConfig({ PAYMENT_PROVIDER_MODE: 'banana' });
    expect(config.effectiveMode).toBe('sandbox');
    expect(config.warnings.join(' ')).toMatch(/defaulting to sandbox/i);
  });

  it('reports credential presence without exposing values', () => {
    const config = loadProviderConfig({
      MPESA_API_KEY: 'secret-key',
      MPESA_PUBLIC_KEY: 'secret-public',
      MPESA_SERVICE_PROVIDER_CODE: 'code',
    });
    const mpesa = config.providers.find((p) => p.id === 'MPESA');
    expect(mpesa?.credentialsPresent).toBe(true);
    expect(JSON.stringify(config)).not.toContain('secret-key');
    expect(JSON.stringify(config)).not.toContain('secret-public');
  });

  it('never returns credentials while live execution is unauthorized', () => {
    expect(
      readProviderCredentials('MPESA', {
        MPESA_API_KEY: 'secret-key',
        MPESA_PUBLIC_KEY: 'secret-public',
        MPESA_SERVICE_PROVIDER_CODE: 'code',
      }),
    ).toBeNull();
  });

  it('refuses credentials placed in NEXT_PUBLIC_ variables', () => {
    expect(() =>
      loadProviderConfig({ NEXT_PUBLIC_MPESA_API_KEY: 'leaked' }),
    ).toThrow(/must not use a NEXT_PUBLIC_ variable/i);
  });
});

describe('PaymentInitiationService — provider failure semantics', () => {
  const service = new PaymentInitiationService();

  beforeEach(() => {
    vi.clearAllMocks();
    mocks.verifyForPaymentInitiation.mockResolvedValue({
      exists: true,
      state: 'PENDING_CREATION',
      amount: 1000,
      currency: 'MZN',
    });
    mocks.rpc.mockResolvedValue({
      data: { success: true, payment_intent_id: 'pi-1' },
      error: null,
    });
  });

  it('reports an adapter exception as a failure, never success', async () => {
    mocks.getProvider.mockReturnValue({
      initiatePayment: vi.fn().mockRejectedValue(new Error('socket hang up')),
    });

    const result = await service.initiate({
      escrowId: 'escrow-1',
      paymentMethod: 'MPESA',
      customerIdentifier: '258840000000',
      userId: 'user-1',
    });

    expect(result.success).toBe(false);
    expect(result.action).toBe('provider_initiation_error');
    expect(result.intentCreated).toBe(true);
    expect(result.providerAccepted).toBe(false);
    expect(result.confirmed).toBe(false);
    expect(result.retryable).toBe(true);
    expect(result.httpStatus).toBe(502);
    expect(result.message).not.toContain('socket hang up');
  });

  it('reports a timeout explicitly without retrying', async () => {
    const timeout = Object.assign(new Error('provider timeout'), { name: 'AbortError' });
    const initiatePayment = vi.fn().mockRejectedValue(timeout);
    mocks.getProvider.mockReturnValue({ initiatePayment });

    const result = await service.initiate({
      escrowId: 'escrow-1',
      paymentMethod: 'MPESA',
      customerIdentifier: '258840000000',
      userId: 'user-1',
    });

    expect(result.success).toBe(false);
    expect(result.action).toBe('provider_initiation_timeout');
    expect(result.retryable).toBe(true);
    expect(result.httpStatus).toBe(504);
    expect(initiatePayment).toHaveBeenCalledTimes(1);
  });

  it('reports a provider rejection without leaking provider text', async () => {
    mocks.getProvider.mockReturnValue({
      initiatePayment: vi.fn().mockResolvedValue({
        success: false,
        message: 'internal provider secret detail',
      }),
    });

    const result = await service.initiate({
      escrowId: 'escrow-1',
      paymentMethod: 'MPESA',
      customerIdentifier: '258840000000',
      userId: 'user-1',
    });

    expect(result.success).toBe(false);
    expect(result.action).toBe('provider_initiation_failed');
    expect(result.intentCreated).toBe(true);
    expect(result.providerAccepted).toBe(false);
    expect(result.httpStatus).toBe(502);
    expect(result.message).not.toContain('internal provider secret detail');
  });

  it('keeps acceptance distinct from confirmation on success', async () => {
    mocks.getProvider.mockReturnValue({
      initiatePayment: vi.fn().mockResolvedValue({
        success: true,
        providerReferenceId: 'ref-1',
        message: 'accepted',
      }),
    });

    const result = await service.initiate({
      escrowId: 'escrow-1',
      paymentMethod: 'MPESA',
      customerIdentifier: '258840000000',
      userId: 'user-1',
    });

    expect(result.success).toBe(true);
    expect(result.providerAccepted).toBe(true);
    expect(result.confirmed).toBe(false);
    expect(result.httpStatus).toBe(201);
  });

  it('never re-invokes the provider for an existing active intent', async () => {
    mocks.rpc.mockResolvedValue({
      data: {
        success: true,
        action: 'existing_payment_intent',
        payment_intent_id: 'pi-existing',
        status: 'INITIATED',
        amount: 1000,
        currency: 'MZN',
      },
      error: null,
    });
    const initiatePayment = vi.fn();
    mocks.getProvider.mockReturnValue({ initiatePayment });

    const result = await service.initiate({
      escrowId: 'escrow-1',
      paymentMethod: 'MPESA',
      customerIdentifier: '258840000000',
      userId: 'user-1',
    });

    expect(result.success).toBe(true);
    expect(result.action).toBe('existing_payment_intent');
    expect(result.providerAccepted).toBe(false);
    expect(result.confirmed).toBe(false);
    expect(initiatePayment).not.toHaveBeenCalled();
  });

  it('maps an authorization failure to a uniform not-found result', async () => {
    mocks.rpc.mockResolvedValue({
      data: null,
      error: { message: 'ACCESS_DENIED: caller is not authorized' },
    });
    const initiatePayment = vi.fn();
    mocks.getProvider.mockReturnValue({ initiatePayment });

    const result = await service.initiate({
      escrowId: 'other-tenant-escrow',
      paymentMethod: 'MPESA',
      customerIdentifier: '258840000000',
      userId: 'user-1',
    });

    expect(result.success).toBe(false);
    expect(result.action).toBe('escrow_not_found');
    expect(result.message).not.toContain('ACCESS_DENIED');
    expect(initiatePayment).not.toHaveBeenCalled();
  });

  it('does not create an intent when the escrow is not ready', async () => {
    mocks.verifyForPaymentInitiation.mockResolvedValue({
      exists: true,
      state: 'FUNDS_LOCKED',
      amount: 1000,
      currency: 'MZN',
    });

    const result = await service.initiate({
      escrowId: 'escrow-1',
      paymentMethod: 'MPESA',
      customerIdentifier: '258840000000',
      userId: 'user-1',
    });

    expect(result.success).toBe(false);
    expect(result.intentCreated).toBe(false);
    expect(result.httpStatus).toBe(400);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });
});

describe('Legacy M-Pesa webhook — false success removed', () => {
  it('is disabled and cannot confirm a payment', () => {
    expect(legacyRoute).toContain('status: 410');
    expect(legacyRoute).toContain('legacy_webhook_disabled');
    expect(legacyRoute).not.toContain('rpc/confirm_payment_via_webhook');
    expect(legacyRoute).not.toContain('c4ii-mock-secret');
    expect(legacyRoute).not.toContain("eventType: 'payment_confirmation'");
  });
});

describe('Unified payment webhook — durable gate before confirmation', () => {
  it('verifies the signature before processing', () => {
    expect(unifiedRoute.indexOf('verifyHmacSignature')).toBeLessThan(
      unifiedRoute.indexOf('processPaymentWebhook(parsed'),
    );
  });

  it('registers and claims the durable event before calling the RPC', () => {
    expect(unifiedRoute).toContain('enterDurableProcessing');
    expect(unifiedRoute.indexOf('enterDurableProcessing({')).toBeLessThan(
      unifiedRoute.indexOf("rpc/confirm_payment_via_webhook"),
    );
  });

  it('fails closed when the durable store is unavailable', () => {
    expect(unifiedRoute).toContain('httpStatus: 503');
    expect(unifiedRoute).toContain('callback was not applied');
  });

  it('does not acknowledge an unclaimable event with 2xx', () => {
    const claimBlock = unifiedRoute.slice(
      unifiedRoute.indexOf('if (!claimed) {'),
      unifiedRoute.indexOf('return { proceed:'),
    );
    expect(claimBlock).toContain('httpStatus: 503');
    expect(claimBlock).toContain('event_not_claimable');
    expect(claimBlock).not.toContain('httpStatus: 200');
  });

  it('requires a provider event id and a valid timestamp before processing', () => {
    expect(unifiedRoute).toContain('Missing or invalid required field: eventId');
    expect(unifiedRoute).toContain('Missing required field: timestamp');
    expect(unifiedRoute).toContain("body: { error: 'Invalid timestamp' }");
  });

  it('records PROCESSED only after the authoritative RPC succeeds', () => {
    expect(unifiedRoute).toContain("finishDurableProcessing(durableGate, 'PROCESSED')");
    expect(unifiedRoute).toContain("finishDurableProcessing(durableGate, 'FAILED'");
  });
});

describe('Provider webhook payload sanitisation', () => {
  it('keeps only flat, bounded, non-sensitive fields', () => {
    const safe = buildSafeProviderPayload({
      eventId: 'evt-1',
      status: 'COMPLETED',
      amount: 100,
      currency: 'MZN',
      customerPhone: '258840000000',
      authorization: 'Bearer secret',
      nested: { secret: 'x' },
      failureReason: 'x'.repeat(500),
    });

    expect(safe.eventId).toBe('evt-1');
    expect(safe.amount).toBe(100);
    expect(safe).not.toHaveProperty('customerPhone');
    expect(safe).not.toHaveProperty('authorization');
    expect(safe).not.toHaveProperty('nested');
    expect(String(safe.failureReason)).toHaveLength(255);
  });

  it('normalises an opaque provider identity without provider assumptions', () => {
    expect(deriveProviderId({ provider: '  M-Pesa  ' })).toBe('m-pesa');
    expect(deriveProviderId({})).toBe('unknown');
  });
});

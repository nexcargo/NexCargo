// NexCargo I-7.4.2 — POST /api/webhooks/refunds
// Authoritative: ESS-001D §13 (Financial Event Rule), MOD-013 §5.5, MOD-005 §4.3/§7.4,
// PROMPT 0 v1.3 (provider is the sole external financial execution authority).
//
// This endpoint is the AUTHORITATIVE EXTERNAL CONFIRMATION channel for refunds.
// NexCargo only prepares and submits refund instructions; the provider executes
// them and reports back here. The handler:
//   * verifies a mandatory HMAC signature and a fresh timestamp (fail closed),
//   * validates instruction identity, provider reference and callback status,
//   * records the event in the durable provider event store (idempotency/retry),
//   * calls public.confirm_refund_via_webhook(), the only path that may set
//     external_confirmation_status='CONFIRMED' and move the refund to CONFIRMED,
//   * acknowledges only after that authoritative write commits.
//
// It never writes confirmation fields directly through PostgREST.
//
// No real provider calls are made here: this is the ingestion boundary for
// provider callbacks. Provider adapters remain inactive until LA-authorized.

import { NextRequest, NextResponse } from 'next/server';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';
import { InMemoryEventEmitter } from '@/shared/events/emitter';
import { EventClassification, EventCriticality } from '@/shared/types/enums';
import {
  buildSafeProviderPayload,
  claimProviderWebhookEvent,
  completeProviderWebhookEvent,
  deriveProviderId,
  ingestProviderWebhookEvent,
} from '@/infrastructure/payments/provider-webhook-event-store';

const WEBHOOK_SECRET = process.env.WEBHOOK_SECRET;
const MAX_TIMESTAMP_SKEW_MS = 5 * 60 * 1000;
const WEBHOOK_STALL_TIMEOUT_SECONDS = 300;
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

async function verifyHmacSignature(payload: string, expectedSignature: string): Promise<boolean> {
  if (!expectedSignature || !WEBHOOK_SECRET) return false;

  try {
    const encoder = new TextEncoder();
    const keyData = encoder.encode(WEBHOOK_SECRET);
    const payloadData = encoder.encode(payload);
    const cryptoKey = await crypto.subtle.importKey(
      'raw', keyData, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'],
    );
    const sigBuffer = await crypto.subtle.sign('HMAC', cryptoKey, payloadData);
    const actualSignature = Array.from(new Uint8Array(sigBuffer))
      .map((b) => b.toString(16).padStart(2, '0')).join('');
    if (actualSignature.length !== expectedSignature.length) return false;
    let result = 0;
    for (let i = 0; i < actualSignature.length; i++) {
      result |= actualSignature.charCodeAt(i) ^ expectedSignature.charCodeAt(i);
    }
    return result === 0;
  } catch {
    return false;
  }
}

function isTimestampFresh(rawTimestamp: string): boolean {
  if (!rawTimestamp) return false;
  const timestamp = Number(rawTimestamp);
  if (!Number.isFinite(timestamp)) return false;
  return Math.abs(Date.now() - timestamp) <= MAX_TIMESTAMP_SKEW_MS;
}

interface StoredRefundEvent {
  instructionId: string;
  status: string;
  processedAt: string;
}

const refundEventCache = new Map<string, StoredRefundEvent>();
const MAX_CACHE_ENTRIES = 10000;

function refundCacheKey(provider: string, eventId: string): string {
  return `${provider.trim().toLowerCase()}:${eventId}`;
}

function isDuplicateRefundEvent(eventId: string): boolean {
  return refundEventCache.has(eventId);
}

function storeProcessedRefundEvent(eventId: string, instructionId: string, status: string): void {
  if (refundEventCache.size >= MAX_CACHE_ENTRIES) {
    refundEventCache.clear();
  }
  refundEventCache.set(eventId, { instructionId, status, processedAt: new Date().toISOString() });
}

interface DurableGate {
  eventId: string;
  workerId: string;
}

type DurableGateResult =
  | { proceed: DurableGate }
  | { respond: { success: boolean; httpStatus: number; body: Record<string, unknown> } };

function refundWebhookWorkerId(): string {
  return `refund-webhook:${globalThis.crypto.randomUUID()}`.slice(0, 100);
}

async function enterDurableProcessing(params: {
  provider: string;
  providerEventId: string;
  eventType: string;
  providerReference: string;
  payload: Record<string, unknown>;
  correlationId: string;
}): Promise<DurableGateResult> {
  try {
    const ingestion = await ingestProviderWebhookEvent({
      provider: params.provider,
      providerEventId: params.providerEventId,
      eventType: params.eventType,
      providerReference: params.providerReference || null,
      payload: params.payload,
      correlationId: params.correlationId,
    });

    if (ingestion.action === 'duplicate' && ingestion.status === 'PROCESSED') {
      return {
        respond: {
          success: true,
          httpStatus: 200,
          body: {
            eventProcessed: false,
            reason: 'idempotent_replay',
            message: 'Duplicate refund event already processed. No financial effect.',
          },
        },
      };
    }

    const workerId = refundWebhookWorkerId();
    const claimed = await claimProviderWebhookEvent(
      workerId,
      ingestion.eventId,
      WEBHOOK_STALL_TIMEOUT_SECONDS,
    );

    if (!claimed) {
      return {
        respond: {
          success: false,
          httpStatus: 503,
          body: {
            eventProcessed: false,
            reason: 'event_not_claimable',
            message: 'Refund event is not yet eligible for processing. Retry shortly.',
          },
        },
      };
    }

    return { proceed: { eventId: claimed.eventId, workerId } };
  } catch {
    return {
      respond: {
        success: false,
        httpStatus: 503,
        body: { error: 'Refund webhook event store unavailable; callback was not applied' },
      },
    };
  }
}

async function finishDurableProcessing(
  gate: DurableGate,
  outcome: 'PROCESSED' | 'FAILED',
  lastError?: string,
): Promise<void> {
  try {
    await completeProviderWebhookEvent(gate.eventId, gate.workerId, outcome, lastError ?? null);
  } catch {
    // The financial effect (if any) already committed. Confirmation is idempotent,
    // so do not turn a committed confirmation into an error.
    console.error('[RefundWebhook] Failed to record durable event outcome:', outcome);
  }
}

async function confirmRefund(params: {
  instructionId: string;
  providerReference: string;
  status: string;
  amount: number | null;
  currency: string | null;
  recipientId: string | null;
  correlationId: string;
}): Promise<{ ok: boolean; status: number; body: Record<string, unknown> }> {
  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!supabaseUrl || !serviceRoleKey) {
    return { ok: false, status: 503, body: { error: 'Refund confirmation unavailable: service role not configured' } };
  }

  try {
    const response = await fetch(`${supabaseUrl}/rest/v1/rpc/confirm_refund_via_webhook`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'apikey': serviceRoleKey,
        'Authorization': `Bearer ${serviceRoleKey}`,
        'Prefer': 'return=representation',
      },
      signal: AbortSignal.timeout(10_000),
      body: JSON.stringify({
        p_instruction_id: params.instructionId,
        p_provider_reference: params.providerReference,
        p_callback_status: params.status,
        p_confirmed_amount: params.amount,
        p_confirmed_currency: params.currency,
        p_recipient_id: params.recipientId,
        p_correlation_id: UUID_PATTERN.test(params.correlationId) ? params.correlationId : null,
      }),
    });

    let parsedBody: Record<string, unknown> = {};
    try {
      const parsed = await response.json();
      if (Array.isArray(parsed)) parsedBody = (parsed[0] ?? {}) as Record<string, unknown>;
      else if (parsed && typeof parsed === 'object') parsedBody = parsed as Record<string, unknown>;
    } catch {
      parsedBody = {};
    }

    if (!response.ok) {
      return { ok: false, status: response.status, body: parsedBody };
    }
    return { ok: true, status: response.status, body: parsedBody };
  } catch {
    return { ok: false, status: 502, body: { error: 'Refund confirmation call failed' } };
  }
}

async function handleRefundWebhook(
  parsed: Record<string, unknown>,
  correlationId: string,
): Promise<{ success: boolean; httpStatus: number; body: Record<string, unknown> }> {
  const instructionId = String(parsed.instructionId ?? '');
  const rawEventId = String(parsed.eventId ?? '').trim();
  const status = String(parsed.status ?? '').toUpperCase();
  const providerId = deriveProviderId(parsed);
  const providerReference = String(
    parsed.providerReferenceId ?? parsed.providerReference ?? parsed.transactionId ?? '',
  ).trim();
  const amountRaw = parsed.amount;
  const amount = amountRaw === undefined || amountRaw === null || amountRaw === ''
    ? null
    : Number(amountRaw);
  const currency = parsed.currency === undefined || parsed.currency === null
    ? null
    : String(parsed.currency).trim();
  const recipientId = parsed.recipientId === undefined || parsed.recipientId === null
    ? null
    : String(parsed.recipientId).trim();

  if (!instructionId || !UUID_PATTERN.test(instructionId)) {
    return { success: false, httpStatus: 400, body: { error: 'Missing or invalid instructionId' } };
  }
  if (!rawEventId || rawEventId.length > 255) {
    return { success: false, httpStatus: 400, body: { error: 'Missing or invalid eventId' } };
  }
  if (!providerReference || providerReference.length > 255) {
    return { success: false, httpStatus: 400, body: { error: 'Missing or invalid provider reference' } };
  }
  if (amount !== null && !Number.isFinite(amount)) {
    return { success: false, httpStatus: 400, body: { error: 'Invalid amount' } };
  }

  const isSuccessStatus = ['COMPLETED', 'CONFIRMED', 'SUCCESS', 'EXECUTED'].includes(status);
  const isFailureStatus = ['FAILED', 'CANCELLED', 'REJECTED'].includes(status);

  if (!isSuccessStatus && !isFailureStatus) {
    return { success: false, httpStatus: 400, body: { error: `Unsupported status: ${status}` } };
  }

  if (isSuccessStatus && (!amount || !currency || !recipientId || !UUID_PATTERN.test(recipientId))) {
    return {
      success: false,
      httpStatus: 400,
      body: { error: 'Refund confirmation requires amount, currency and a valid recipientId' },
    };
  }

  // Fast-path replay suppression (provider-scoped).
  const eventId = refundCacheKey(providerId, rawEventId);
  if (isDuplicateRefundEvent(eventId)) {
    return {
      success: true,
      httpStatus: 200,
      body: {
        eventProcessed: false,
        reason: 'idempotent_replay',
        message: 'Duplicate refund webhook ignored. No financial effect.',
      },
    };
  }

  const durable = await enterDurableProcessing({
    provider: providerId,
    providerEventId: rawEventId,
    eventType: String(parsed.eventType ?? `refund_${status.toLowerCase()}`).slice(0, 100),
    providerReference,
    payload: buildSafeProviderPayload(parsed),
    correlationId,
  });
  if ('respond' in durable) return durable.respond;
  const durableGate = durable.proceed;

  const applied = await confirmRefund({
    instructionId,
    providerReference,
    status,
    amount,
    currency,
    recipientId,
    correlationId,
  });

  if (!applied.ok) {
    const message = String(applied.body.message ?? applied.body.error ?? 'refund_confirmation_failed');
    await finishDurableProcessing(durableGate, 'FAILED', message);
    const permanent =
      /MISMATCH|NOT_ACCEPTED|NOT_FOUND|INVALID_CALLBACK_STATUS|NOT_FOUND|UNAUTHORIZED/.test(message);
    return {
      success: false,
      httpStatus: permanent ? 409 : 502,
      body: { error: message },
    };
  }

  await finishDurableProcessing(durableGate, 'PROCESSED');
  storeProcessedRefundEvent(eventId, instructionId, status);

  const action = String(applied.body.action ?? '');
  const fundsMoved = applied.body.funds_moved === true;
  const accountingStatus = applied.body.accounting_status ?? 'NOT_APPLICABLE';
  const accountingRecognized = applied.body.accounting_recognized === true;

  if (fundsMoved) {
    // Emitted only after authoritative provider confirmation. I-7 WS2: the
    // confirmation RPC recognises the accounting atomically in the same
    // transaction (funded / recovery / commission-reversal ledger pairs), so
    // accountingRecognized is now evidence that recognition committed.
    try {
      const { getEventBus } = await import('@/shared/events/handler-registry');
      const emitter = InMemoryEventEmitter.createEvent({
        eventType: 'refundExternallyConfirmed',
        sourceModule: 'MOD-013',
        aggregateId: instructionId,
        aggregateType: 'RefundOutboundInstruction',
        payload: {
          refundId: String(applied.body.refund_id ?? ''),
          amount: applied.body.amount,
          currency: applied.body.currency,
          recipientId: applied.body.recipient_id,
          externalExecution: 'PROVIDER_CONFIRMED',
          accountingStatus,
          accountingRecognized,
          fundedRefundAmount: applied.body.funded_refund_amount,
          commissionReversalAmount: applied.body.commission_reversal_amount,
          recoveryRefundAmount: applied.body.recovery_refund_amount,
          ledgerTransactionReference: applied.body.ledger_transaction_reference,
          recoveryObligationRecognized: applied.body.recovery_obligation_recognized === true,
        },
        classification: EventClassification.FINANCIAL,
        criticality: EventCriticality.CRITICAL,
        correlationId,
      });
      await getEventBus().publish(emitter);
    } catch (emissionErr: unknown) {
      const message = emissionErr instanceof Error ? emissionErr.message : String(emissionErr);
      console.error('[RefundWebhook] Event emission failed (non-blocking):', message);
    }
  }

  return {
    success: true,
    httpStatus: 200,
    body: {
      eventProcessed: true,
      eventType: applied.body.action === 'refund_confirmation_failed' ? 'refund_failure' : 'refund_confirmation',
      instructionId,
      action,
      providerReference,
      refundStatus: applied.body.refund_status,
      fundsMoved,
      externalExecution: applied.body.external_execution,
      accountingStatus,
      accountingRecognized,
      message: String(
        applied.body.message ??
          (applied.body.action === 'refund_confirmation_failed'
            ? 'Refund failure recorded (no financial effect).'
            : 'Refund externally confirmed.'),
      ),
    },
  };
}

export async function POST(request: NextRequest) {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    const rawBody = await request.text();

    let parsed: Record<string, unknown>;
    try {
      parsed = JSON.parse(rawBody) as Record<string, unknown>;
    } catch {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Invalid JSON body', code: 'ERR_WEB_400' }, correlationId),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const signatureHeader = request.headers.get('x-webhook-signature') ?? '';
    const isValidSig = await verifyHmacSignature(rawBody, signatureHeader);
    if (!isValidSig) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Webhook signature verification failed', code: 'ERR_WEB_401' }, correlationId),
        { status: 401, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const timestampHeader = request.headers.get('x-webhook-timestamp') ?? '';
    if (!isTimestampFresh(timestampHeader)) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Webhook timestamp missing or outside allowed skew', code: 'ERR_WEB_401' }, correlationId),
        { status: 401, headers: { 'x-correlation-id': correlationId } },
      );
    }

    const result = await handleRefundWebhook(parsed, correlationId);

    return NextResponse.json(
      wrapInContractFramework(result.body, correlationId),
      { status: result.httpStatus, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    console.error('[RefundWebhook] Error:', error);
    return NextResponse.json(
      wrapInContractFramework({ error: 'Internal server error', code: 'ERR_WEB_500' }, correlationId),
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

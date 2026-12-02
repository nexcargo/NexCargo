// NexCargo C4 / I-7-FIN-01 — POST /api/webhooks/settlement
// Authoritative: ESS-001D §13 (Financial Event Rule), MOD-013 §5.5 (Financial Flow
// State Machine), MOD-005 §4.3/§7.4, PROMPT 0 v1.3 (provider is the sole external
// financial execution authority).
//
// This endpoint is the AUTHORITATIVE EXTERNAL CONFIRMATION channel for settlements.
// NexCargo only issues settlement instructions; the bank/provider executes them and
// reports back here. The handler:
//   * verifies a mandatory HMAC signature and a fresh timestamp (fail closed),
//   * validates settlement identity, provider reference and callback status,
//   * records the event in the durable provider event store (idempotency/retry),
//   * calls public.confirm_settlement_via_webhook(), the only path that may set
//     approval_status=EXECUTED, release the escrow and align ledger movements,
//   * acknowledges only after that authoritative write commits.
//
// It never writes approval_status or escrow state directly through PostgREST.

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

/**
 * Fail-closed HMAC verification. An unsigned request, a missing server secret,
 * a malformed signature, or a signature mismatch all reject.
 */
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

/** Reject replayed/stale provider callbacks outside the allowed clock skew. */
function isTimestampFresh(rawTimestamp: string): boolean {
  if (!rawTimestamp) return false;
  const timestamp = Number(rawTimestamp);
  if (!Number.isFinite(timestamp)) return false;
  return Math.abs(Date.now() - timestamp) <= MAX_TIMESTAMP_SKEW_MS;
}

// In-memory deduplication cache: fast path only. The durable event store below is
// the authority for duplicate suppression, retries and crash recovery.
interface StoredSettlementEvent {
  settlementId: string;
  status: string;
  processedAt: string;
}

const settlementEventCache = new Map<string, StoredSettlementEvent>();
const MAX_CACHE_ENTRIES = 10000;

function settlementCacheKey(provider: string, eventId: string): string {
  return `${provider.trim().toLowerCase()}:${eventId}`;
}

function isDuplicateSettlementEvent(eventId: string): boolean {
  return settlementEventCache.has(eventId);
}

function storeProcessedSettlement(eventId: string, settlementId: string, status: string): void {
  if (settlementEventCache.size >= MAX_CACHE_ENTRIES) {
    settlementEventCache.clear();
  }
  settlementEventCache.set(eventId, { settlementId, status, processedAt: new Date().toISOString() });
}

interface DurableGate {
  eventId: string;
  workerId: string;
}

type DurableGateResult =
  | { proceed: DurableGate }
  | { respond: { success: boolean; httpStatus: number; body: Record<string, unknown> } };

function webhookWorkerId(): string {
  return `settlement-webhook:${globalThis.crypto.randomUUID()}`.slice(0, 100);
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
            message: 'Duplicate settlement event already processed. No financial effect.',
          },
        },
      };
    }

    const workerId = webhookWorkerId();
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
            message: 'Settlement event is not yet eligible for processing. Retry shortly.',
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
        body: { error: 'Webhook event store unavailable; callback was not applied' },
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
    console.error('[SettlementWebhook] Failed to record durable event outcome:', outcome);
  }
}

interface ConfirmationResult {
  success: boolean;
  httpStatus: number;
  body: Record<string, unknown>;
}

/** Calls the only RPC permitted to complete a settlement. */
async function confirmSettlement(params: {
  settlementId: string;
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
    return { ok: false, status: 503, body: { error: 'Settlement confirmation unavailable: service role not configured' } };
  }

  try {
    const response = await fetch(`${supabaseUrl}/rest/v1/rpc/confirm_settlement_via_webhook`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'apikey': serviceRoleKey,
        'Authorization': `Bearer ${serviceRoleKey}`,
        'Prefer': 'return=representation',
      },
      signal: AbortSignal.timeout(10_000),
      body: JSON.stringify({
        p_settlement_id: params.settlementId,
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
    return { ok: false, status: 502, body: { error: 'Settlement confirmation call failed' } };
  }
}

async function processSettlementWebhook(
  parsed: Record<string, unknown>,
  correlationId: string,
): Promise<ConfirmationResult> {
  const settlementId = String(parsed.settlementId ?? '');
  const rawEventId = String(parsed.eventId ?? '').trim();
  const status = String(parsed.status ?? '').toUpperCase();
  const providerId = deriveProviderId(parsed);
  const providerReference = String(
    parsed.providerReferenceId ?? parsed.bankReference ?? parsed.transactionId ?? '',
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
  const failureReason = String(parsed.failureReason ?? '');
  const eventId = settlementCacheKey(providerId, rawEventId);

  if (!settlementId || !UUID_PATTERN.test(settlementId)) {
    return { success: false, httpStatus: 400, body: { error: 'Missing or invalid settlementId' } };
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

  // Fast-path replay suppression (provider-scoped).
  if (isDuplicateSettlementEvent(eventId)) {
    return {
      success: true,
      httpStatus: 200,
      body: {
        eventProcessed: false,
        reason: 'idempotent_replay',
        message: 'Duplicate settlement webhook ignored. No financial effect.',
      },
    };
  }

  if (isSuccessStatus && (!amount || !currency || !recipientId || !UUID_PATTERN.test(recipientId))) {
    // Confirmation evidence must be complete before it can be authoritative.
    return {
      success: false,
      httpStatus: 400,
      body: { error: 'Settlement confirmation requires amount, currency and a valid recipientId' },
    };
  }

  const durable = await enterDurableProcessing({
    provider: providerId,
    providerEventId: rawEventId,
    eventType: String(parsed.eventType ?? `settlement_${status.toLowerCase()}`).slice(0, 100),
    providerReference,
    payload: buildSafeProviderPayload(parsed),
    correlationId,
  });
  if ('respond' in durable) return durable.respond;
  const durableGate = durable.proceed;

  const applied = await confirmSettlement({
    settlementId,
    providerReference,
    status,
    amount,
    currency,
    recipientId,
    correlationId,
  });

  if (!applied.ok) {
    const message = String(applied.body.message ?? applied.body.error ?? 'settlement_confirmation_failed');
    await finishDurableProcessing(durableGate, 'FAILED', message);
    // Permanent evidence/state conflicts should not be retried indefinitely.
    const permanent =
      /MISMATCH|NOT_INSTRUCTED|NOT_FOUND|INVALID_CALLBACK_STATUS|NOT_AWAITING_RELEASE|NOT_COMPLETED/.test(message);
    return {
      success: false,
      httpStatus: permanent ? 409 : 502,
      body: { error: message },
    };
  }

  await finishDurableProcessing(durableGate, 'PROCESSED');
  storeProcessedSettlement(eventId, settlementId, status);

  const action = String(applied.body.action ?? '');
  const fundsMoved = applied.body.funds_moved === true;
  const failed = action === 'settlement_confirmation_failed';

  if (fundsMoved) {
    // settlementCompleted is emitted only after authoritative provider confirmation.
    try {
      const { getEventBus } = await import('@/shared/events/handler-registry');
      const emitter = InMemoryEventEmitter.createEvent({
        eventType: 'settlementCompleted',
        sourceModule: 'MOD-013',
        aggregateId: settlementId,
        aggregateType: 'SettlementRequest',
        payload: {
          shipper_id: String(applied.body.shipper_id ?? ''),
          escrowId: String(applied.body.escrow_id ?? ''),
        },
        classification: EventClassification.FINANCIAL,
        criticality: EventCriticality.CRITICAL,
        correlationId,
      });
      await getEventBus().publish(emitter);
    } catch (emissionErr: unknown) {
      const message = emissionErr instanceof Error ? emissionErr.message : String(emissionErr);
      console.error('[SettlementWebhook] Event emission failed (non-blocking):', message);
    }
  }

  return {
    success: true,
    httpStatus: 200,
    body: {
      eventProcessed: true,
      eventType: failed ? 'settlement_failure' : 'settlement_confirmation',
      settlementId,
      action,
      providerReference,
      approvalStatus: fundsMoved ? 'EXECUTED' : undefined,
      escrowStateAfter: applied.body.escrow_state_after,
      fundsMoved,
      externalExecution: applied.body.external_execution,
      failureReason: failed ? failureReason || 'Provider reported failure' : undefined,
      message: String(
        applied.body.message ??
          (failed
            ? 'Settlement failure recorded (no financial effect).'
            : 'Settlement externally confirmed.'),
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

    // Signature is mandatory. No header or no configured secret -> reject.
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

    const result = await processSettlementWebhook(parsed, correlationId);

    return NextResponse.json(
      wrapInContractFramework(result.body, correlationId),
      { status: result.httpStatus, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    console.error('[SettlementWebhook] Error:', error);
    return NextResponse.json(
      wrapInContractFramework({ error: 'Internal server error', code: 'ERR_WEB_500' }, correlationId),
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

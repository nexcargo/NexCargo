// NexCargo C4 — POST /api/webhooks/payment (Unified Payment Webhook Handler)
// Authoritative: ESS-001D §4 (Webhook Verification), MOD-013 §7.3 (Ledger Immutability)
// Replaces the mock-only mpesa/settlement webhooks with a real unified handler.
// Processes provider callbacks, updates payment intents, advances escrow state, creates ledger entries.
// Idempotent: duplicate webhooks produce no duplicate financial effects.

import { NextRequest, NextResponse } from 'next/server';
import { ValidationError } from '@/shared/errors/app-errors';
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

/** Webhook HMAC secret. Must be configured; unsigned callbacks are rejected. */
const WEBHOOK_SECRET = process.env.WEBHOOK_SECRET;
const MAX_TIMESTAMP_SKEW_MS = 5 * 60 * 1000; // ±5 minutes

// ============================================================
// HMAC-SHA256 Signature Verification
// ============================================================

async function verifyHmacSignature(payload: string, expectedSignature: string): Promise<boolean> {
  // Fail closed: no signature or no configured secret means the callback is untrusted.
  if (!expectedSignature || !WEBHOOK_SECRET) return false;

  try {
    const encoder = new TextEncoder();
    const keyData = encoder.encode(WEBHOOK_SECRET);
    const payloadData = encoder.encode(payload);

    const cryptoKey = await crypto.subtle.importKey(
      'raw',
      keyData,
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['sign'],
    );
    const sigBuffer = await crypto.subtle.sign('HMAC', cryptoKey, payloadData);
    const actualSignature = Array.from(new Uint8Array(sigBuffer))
      .map((b) => b.toString(16).padStart(2, '0'))
      .join('');

    // Constant-time comparison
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

// ============================================================
// In-memory deduplication cache (production should use DB-based idempotency)
// ============================================================

interface StoredEventId {
  referenceId: string;
  status: string;
  processedAt: string;
}

const eventIdCache = new Map<string, StoredEventId>();

function eventCacheKey(provider: string, eventId: string): string {
  return `${provider.trim().toLowerCase()}:${eventId}`;
}

function isDuplicateEvent(key: string): boolean {
  return eventIdCache.has(key);
}

function storeProcessedEvent(key: string, ref: string, status: string): void {
  eventIdCache.set(key, {
    referenceId: ref,
    status,
    processedAt: new Date().toISOString(),
  });
  // Bound memory in long-lived processes.
  if (eventIdCache.size > 10000) {
    eventIdCache.clear();
  }
}

// ============================================================
// Durable inbound event processing (I-7.2.1)
// ============================================================
// The in-memory cache above is only a fast path. The durable store is the
// authority for duplicate suppression, retries and crash recovery.

const WEBHOOK_STALL_TIMEOUT_SECONDS = 300;

interface DurableGate {
  eventId: string;
  workerId: string;
}

type DurableGateResult =
  | { proceed: DurableGate }
  | { respond: { success: boolean; httpStatus: number; body: Record<string, unknown> } };

function webhookWorkerId(): string {
  // Per-request unguessable identity. Never derived from a client header, so a
  // replayed request cannot reproduce a prior worker's claim token.
  return `payment-webhook:${globalThis.crypto.randomUUID()}`.slice(0, 100);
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
            message: 'Duplicate provider event already processed. No financial effect.',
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
      // The event exists but is not currently claimable: another worker holds a
      // live claim, or a retry is scheduled / attempts are exhausted. Do NOT
      // acknowledge with 2xx — the provider must retry, otherwise a payment
      // confirmation could be silently lost.
      return {
        respond: {
          success: false,
          httpStatus: 503,
          body: {
            eventProcessed: false,
            reason: 'event_not_claimable',
            message: 'Provider event is not yet eligible for processing. Retry shortly.',
          },
        },
      };
    }

    return { proceed: { eventId: claimed.eventId, workerId } };
  } catch {
    // Fail closed: without durable bookkeeping we do not confirm the payment.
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
    // The financial effect (if any) already committed. A stalled row is
    // reclaimed by the durable store after the stall timeout, and confirmation
    // is idempotent, so do not turn a committed confirmation into an error.
    console.error('[Webhook] Failed to record durable event outcome:', outcome);
  }
}

// ============================================================
// Core Webhook Processing — Connects to SECDEF functions
// ============================================================

async function processPaymentWebhook(parsed: Record<string, unknown>, correlationId: string): Promise<{
  success: boolean;
  httpStatus: number;
  body: Record<string, unknown>;
}> {
  const referenceId = String(parsed.referenceId ?? '');
  const paymentIntentId = String(parsed.paymentIntentId ?? parsed.referenceId ?? '');
  const status = String(parsed.status ?? '').toUpperCase();
  const parsedEventId = parsed.eventId;
  const rawEventId =
    parsedEventId === undefined || parsedEventId === null ? '' : String(parsedEventId).trim();
  const parsedTimestamp = parsed.timestamp;
  const amount = Number(parsed.amount ?? 0);
  const currency = String(parsed.currency ?? 'MZN');
  const providerId = deriveProviderId(parsed);
  const providerReference = String(parsed.providerReferenceId ?? parsed.transactionId ?? '');
  const failureReason = String(parsed.failureReason ?? '');
  // Provider-scoped cache identity: two providers may legitimately reuse an id.
  const eventId = eventCacheKey(providerId, rawEventId);

  // Step 2: Validate required fields. Provider identity, event identity and a
  // parseable timestamp are mandatory so replay protection cannot be bypassed.
  if (!paymentIntentId) {
    return { success: false, httpStatus: 400, body: { error: 'Missing required field: paymentIntentId or referenceId' } };
  }
  if (rawEventId === '' || rawEventId.length > 255) {
    return { success: false, httpStatus: 400, body: { error: 'Missing or invalid required field: eventId' } };
  }

  if (
    parsedTimestamp === undefined ||
    parsedTimestamp === null ||
    String(parsedTimestamp).trim() === ''
  ) {
    return { success: false, httpStatus: 400, body: { error: 'Missing required field: timestamp' } };
  }
  const providedTime = new Date(String(parsedTimestamp)).getTime();
  if (isNaN(providedTime)) {
    return { success: false, httpStatus: 400, body: { error: 'Invalid timestamp' } };
  }
  // Reject only timestamps too far in the future. Past timestamps are allowed:
  // the durable (provider, event_id) uniqueness and idempotent confirmation are
  // the replay authority, and providers may retry the same signed body after
  // the skew window.
  if (providedTime - Date.now() > MAX_TIMESTAMP_SKEW_MS) {
    return { success: false, httpStatus: 400, body: { error: 'Timestamp outside acceptable window' } };
  }

  // Step 1: Replay protection (in-memory fast path, scoped per provider).
  if (isDuplicateEvent(eventId)) {
    return {
      success: true,
      httpStatus: 200,
      body: {
        eventProcessed: false,
        reason: 'idempotent_replay',
        message: 'Duplicate webhook ignored. No financial effect.',
      },
    };
  }

  const isSuccessStatus =
    status === 'COMPLETED' || status === 'CONFIRMED' || status === 'SUCCESS';
  const isFailureStatus =
    status === 'FAILED' || status === 'CANCELLED' || status === 'REJECTED';

  // Acknowledged but non-final statuses do not touch the durable store or DB.
  if (!isSuccessStatus && !isFailureStatus) {
    if (status === 'PENDING') {
      return {
        success: true,
        httpStatus: 200,
        body: {
          eventProcessed: true,
          eventType: 'payment_pending',
          paymentIntentId,
          message: 'Payment pending acknowledgment.',
        },
      };
    }
    return {
      success: false,
      httpStatus: 400,
      body: { error: `Unsupported callback status: ${status}` },
    };
  }

  // Step 2b: durable registration + atomic claim before any confirmation.
  // Unverified callbacks never reach this point (signature checked upstream),
  // and a failed store leaves the payment unconfirmed (fail closed).
  const durable = await enterDurableProcessing({
    provider: providerId,
    providerEventId: rawEventId,
    eventType: String(parsed.eventType ?? status).slice(0, 100),
    providerReference,
    payload: buildSafeProviderPayload(parsed),
    correlationId,
  });

  if ('respond' in durable) return durable.respond;
  const durableGate = durable.proceed;

  // Step 3: Process based on status
  if (isSuccessStatus) {
    // Call SECDEF function to update payment intent and advance escrow
    // This is done via a direct fetch to the Supabase REST API since we're in an edge route
    // The SECDEF function handles all validation, state transitions, and ledger entry creation
    let secdefSuccess = false;
    try {
      const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
      const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;

      if (supabaseUrl && serviceRoleKey) {
        const secdefResponse = await fetch(`${supabaseUrl}/rest/v1/rpc/confirm_payment_via_webhook`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'apikey': serviceRoleKey,
            'Authorization': `Bearer ${serviceRoleKey}`,
            'Prefer': 'return=representation',
          },
          signal: AbortSignal.timeout(10_000),
          body: JSON.stringify({
            p_payment_intent_id: paymentIntentId,
            p_provider_reference: providerReference,
            p_callback_status: 'COMPLETED',
            p_correlation_id: null,
          }),
        });

        if (!secdefResponse.ok) {
          console.error('[Webhook] SECDEF confirm_payment_via_webhook returned non-OK status:', secdefResponse.status);
        } else {
          secdefSuccess = true;
        }
      } else {
        // No DB configured — skip SECDEF call, do not emit events
        console.warn('[Webhook] SECDEF skipped: missing Supabase credentials');
      }
    } catch (_err) {
      // SECDEF call failed — log but do NOT emit success events
      console.error('[Webhook] SECDEF confirm_payment_via_webhook failed:', _err);
    }

    // Do not acknowledge success unless the authoritative SECDEF write committed.
    if (!secdefSuccess) {
      await finishDurableProcessing(durableGate, 'FAILED', 'payment_confirmation_failed');
      return {
        success: false,
        httpStatus: 502,
        body: { error: 'Payment confirmation failed; provider callback was not applied' },
      };
    }

    await finishDurableProcessing(durableGate, 'PROCESSED');
    storeProcessedEvent(eventId, referenceId, 'COMPLETED');

    // C5 Increment 1 — Emit escrowLockConfirmed + paymentConfirmed canonical events ONLY if SECDEF succeeded
    if (secdefSuccess) {
      try {
        const { getEventBus } = await import('@/shared/events/handler-registry');
        const emitter1 = InMemoryEventEmitter.createEvent({
          eventType: 'escrowLockConfirmed',
          sourceModule: 'MOD-005',
          aggregateId: paymentIntentId,
          aggregateType: 'Escrow',
          payload: {
            shipper_id: parsed.shipperId ?? '',
            transporter_id: parsed.transporterId ?? '',
          },
          classification: EventClassification.FINANCIAL,
          criticality: EventCriticality.CRITICAL,
          correlationId,
        });
        const emitter2 = InMemoryEventEmitter.createEvent({
          eventType: 'paymentConfirmed',
          sourceModule: 'MOD-005',
          aggregateId: paymentIntentId,
          aggregateType: 'PaymentIntent',
          payload: {
            shipper_id: parsed.shipperId ?? '',
            transporter_id: parsed.transporterId ?? '',
            amount,
            currency,
          },
          classification: EventClassification.FINANCIAL,
          criticality: EventCriticality.CRITICAL,
          correlationId,
        });
        await getEventBus().publishBatch([emitter1, emitter2]);
      } catch (emissionErr: unknown) {
        const message = emissionErr instanceof Error ? emissionErr.message : String(emissionErr);
        console.error('[PaymentWebhook] Event emission failed (non-blocking):', message);
      }
    }

    return {
      success: true,
      httpStatus: 200,
      body: {
        eventProcessed: true,
        eventType: 'payment_confirmation',
        paymentIntentId,
        providerReference: providerReference || undefined,
        amount,
        currency,
        message: 'Payment confirmed. Escrow locked. Ledger entries created.',
      },
    };
  }

  // FAILED/CANCELLED/REJECTED status
  if (isFailureStatus) {
    let secdefSuccess = false;
    try {
      const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
      const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;

      if (supabaseUrl && serviceRoleKey) {
        const secdefResponse = await fetch(`${supabaseUrl}/rest/v1/rpc/confirm_payment_via_webhook`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'apikey': serviceRoleKey,
            'Authorization': `Bearer ${serviceRoleKey}`,
            'Prefer': 'return=representation',
          },
          signal: AbortSignal.timeout(10_000),
          body: JSON.stringify({
            p_payment_intent_id: paymentIntentId,
            p_provider_reference: providerReference,
            p_callback_status: 'FAILED',
            p_correlation_id: null,
          }),
        });

        if (!secdefResponse.ok) {
          console.error('[Webhook] SECDEF confirm_payment_via_webhook (failure) returned non-OK status:', secdefResponse.status);
        } else {
          secdefSuccess = true;
        }
      } else {
        console.warn('[Webhook] SECDEF skipped: missing Supabase credentials');
      }
    } catch (_err) {
      console.error('[Webhook] SECDEF confirm_payment_via_webhook (failure) failed:', _err);
    }

    // Do not acknowledge success unless the authoritative SECDEF write committed.
    if (!secdefSuccess) {
      await finishDurableProcessing(durableGate, 'FAILED', 'payment_failure_callback_failed');
      return {
        success: false,
        httpStatus: 502,
        body: { error: 'Payment failure callback could not be applied' },
      };
    }

    await finishDurableProcessing(durableGate, 'PROCESSED');
    storeProcessedEvent(eventId, referenceId, 'FAILED');

    // C5 Increment 1 — Emit paymentFailed canonical event ONLY if SECDEF successfully processed the failure outcome
    if (secdefSuccess) {
      try {
        const { getEventBus } = await import('@/shared/events/handler-registry');
        const emitter = InMemoryEventEmitter.createEvent({
          eventType: 'paymentFailed',
          sourceModule: 'MOD-005',
          aggregateId: paymentIntentId,
          aggregateType: 'PaymentIntent',
          payload: {
            shipper_id: parsed.shipperId ?? '',
            failure_reason: failureReason || 'Provider reported failure',
          },
          classification: EventClassification.FINANCIAL,
          criticality: EventCriticality.CRITICAL,
          correlationId,
        });
        await getEventBus().publish(emitter);
      } catch (emissionErr: unknown) {
        const message = emissionErr instanceof Error ? emissionErr.message : String(emissionErr);
        console.error('[PaymentWebhook] Event emission failed (non-blocking):', message);
      }
    }

    return {
      success: true,
      httpStatus: 200,
      body: {
        eventProcessed: true,
        eventType: 'payment_failure',
        paymentIntentId,
        failureReason: failureReason || 'Provider reported failure',
        message: 'Payment failed per provider callback.',
      },
    };
  }

  // Defensive fallback; every status is handled above.
  return {
    success: false,
    httpStatus: 400,
    body: { error: `Unsupported callback status: ${status}` },
  };
}

// ============================================================
// Route Handler
// ============================================================

export async function POST(request: NextRequest) {
  const correlationId = resolveCorrelationId(Object.fromEntries(request.headers.entries()));
  createCorrelationContext({ correlationId });

  try {
    // Read raw body BEFORE parsing (for signature verification)
    const rawBody = await request.text();

    // Parse JSON
    let parsed: Record<string, unknown>;
    try {
      parsed = JSON.parse(rawBody) as Record<string, unknown>;
    } catch {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Invalid JSON body', code: 'ERR_WEB_400' }, correlationId),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    // Extract signature header
    const signatureHeader = request.headers.get('x-webhook-signature') ?? '';

    // Step 1: Verify signature
    const isValidSig = await verifyHmacSignature(rawBody, signatureHeader);
    if (!isValidSig) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Webhook signature verification failed', code: 'ERR_WEB_401' }, correlationId),
        { status: 401, headers: { 'x-correlation-id': correlationId } },
      );
    }

    // Step 2: Process payload
    const result = await processPaymentWebhook(parsed, correlationId);

    return NextResponse.json(
      wrapInContractFramework(result.body, correlationId),
      { status: result.httpStatus, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    if (error instanceof ValidationError) {
      return NextResponse.json(
        wrapInContractFramework({ error: error.message, code: error.code }, correlationId),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }
    return NextResponse.json(
      wrapInContractFramework({ error: 'Internal server error processing webhook', code: 'ERR_WEB_500' }, correlationId),
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

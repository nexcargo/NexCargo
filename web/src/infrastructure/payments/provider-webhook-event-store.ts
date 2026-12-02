// NexCargo — I-7.2.1 durable inbound provider webhook event store
// Authority: I-7.2.1 provider integration foundation.
//
// Server-only adapter over the SECURITY DEFINER functions in migration 085.
// It records inbound provider events, claims them for a worker, and records the
// outcome. It NEVER confirms a payment: callers must still invoke
// public.confirm_payment_via_webhook() after signature verification.

import { createAdminClient } from '@/infrastructure/database/supabase';

export type ProviderWebhookProcessingStatus =
  | 'RECEIVED'
  | 'PROCESSING'
  | 'PROCESSED'
  | 'FAILED'
  | 'IGNORED';

export type ProviderWebhookOutcome = 'PROCESSED' | 'FAILED' | 'IGNORED';

export interface IngestProviderWebhookEventInput {
  provider: string;
  providerEventId: string;
  eventType: string;
  providerReference?: string | null;
  payload?: Record<string, unknown>;
  correlationId?: string | null;
}

export interface IngestProviderWebhookEventResult {
  action: 'accepted' | 'duplicate';
  eventId: string;
  status: ProviderWebhookProcessingStatus;
  processedAt: string | null;
}

export interface ClaimedProviderWebhookEvent {
  eventId: string;
  provider: string;
  providerEventId: string;
  providerReference: string | null;
  eventType: string;
  payload: Record<string, unknown>;
  attempts: number;
  correlationId: string | null;
}

const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Fields safe to persist. Deliberately excludes auth headers, phone numbers,
 *  customer identity and any nested provider objects. */
const SAFE_PAYLOAD_FIELDS = [
  'eventId',
  'eventType',
  'paymentIntentId',
  'settlementId',
  'recipientId',
  'referenceId',
  'provider',
  'providerId',
  'providerReferenceId',
  'bankReference',
  'transactionId',
  'status',
  'amount',
  'currency',
  'timestamp',
  'failureReason',
] as const;

function asUuidOrNull(value: string | null | undefined): string | null {
  if (!value) return null;
  return UUID_PATTERN.test(value) ? value : null;
}

function safeScalar(value: unknown): string | number | boolean | null {
  if (value === null || value === undefined) return null;
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;
  if (typeof value === 'boolean') return value;
  if (typeof value === 'string') return value.slice(0, 255);
  return null;
}

/**
 * Reduces a provider payload to a bounded, flat, non-sensitive diagnostic set.
 * Nested objects/arrays are dropped rather than persisted.
 */
export function buildSafeProviderPayload(
  parsed: Record<string, unknown>,
): Record<string, unknown> {
  const safe: Record<string, unknown> = {};
  for (const field of SAFE_PAYLOAD_FIELDS) {
    const value = safeScalar(parsed[field]);
    if (value !== null) safe[field] = value;
  }
  return safe;
}

/** Provider identity is opaque; unknown values are normalised, not assumed. */
export function deriveProviderId(parsed: Record<string, unknown>): string {
  const raw = parsed.provider ?? parsed.providerId ?? 'unknown';
  const value = String(raw).trim().toLowerCase().slice(0, 50);
  return value === '' ? 'unknown' : value;
}

async function adminClient() {
  return createAdminClient();
}

export async function ingestProviderWebhookEvent(
  input: IngestProviderWebhookEventInput,
): Promise<IngestProviderWebhookEventResult> {
  const db = await adminClient();
  const { data, error } = await db.rpc('ingest_provider_webhook_event', {
    p_provider: input.provider,
    p_provider_event_id: input.providerEventId,
    p_event_type: input.eventType,
    p_provider_reference: input.providerReference ?? null,
    p_payload: input.payload ?? {},
    p_correlation_id: asUuidOrNull(input.correlationId),
  });

  if (error) {
    console.error('[ProviderWebhookStore] ingest failed:', error.message);
    throw new Error('PROVIDER_WEBHOOK_STORE_UNAVAILABLE');
  }

  const row = (data ?? {}) as Record<string, unknown>;
  return {
    action: row.action === 'duplicate' ? 'duplicate' : 'accepted',
    eventId: String(row.event_id ?? ''),
    status: String(row.status ?? 'RECEIVED') as ProviderWebhookProcessingStatus,
    processedAt: (row.processed_at as string | null | undefined) ?? null,
  };
}

export async function claimProviderWebhookEvent(
  workerId: string,
  eventId: string,
  stallTimeoutSeconds = 300,
): Promise<ClaimedProviderWebhookEvent | null> {
  const db = await adminClient();
  const { data, error } = await db.rpc('claim_provider_webhook_event', {
    p_worker_id: workerId,
    p_event_id: eventId,
    p_stall_timeout_seconds: stallTimeoutSeconds,
  });

  if (error) {
    console.error('[ProviderWebhookStore] claim failed:', error.message);
    throw new Error('PROVIDER_WEBHOOK_STORE_UNAVAILABLE');
  }

  const row = (data ?? {}) as Record<string, unknown>;
  if (row.action !== 'claimed' || !row.event_id) return null;

  return {
    eventId: String(row.event_id),
    provider: String(row.provider ?? ''),
    providerEventId: String(row.provider_event_id ?? ''),
    providerReference: (row.provider_reference as string | null | undefined) ?? null,
    eventType: String(row.event_type ?? ''),
    payload:
      row.payload && typeof row.payload === 'object'
        ? (row.payload as Record<string, unknown>)
        : {},
    attempts: Number(row.attempts ?? 0),
    correlationId: (row.correlation_id as string | null | undefined) ?? null,
  };
}

export async function completeProviderWebhookEvent(
  eventId: string,
  workerId: string,
  outcome: ProviderWebhookOutcome,
  lastError?: string | null,
  nextAttemptAt?: string | null,
): Promise<void> {
  const db = await adminClient();
  const { error } = await db.rpc('complete_provider_webhook_event', {
    p_event_id: eventId,
    p_worker_id: workerId,
    p_status: outcome,
    p_last_error: lastError ?? null,
    p_next_attempt_at: nextAttemptAt ?? null,
  });

  if (error) {
    console.error('[ProviderWebhookStore] complete failed:', error.message);
    throw new Error('PROVIDER_WEBHOOK_STORE_UNAVAILABLE');
  }
}

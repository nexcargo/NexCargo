// NexCargo C4 — POST /api/webhooks/settlement (Settlement Confirmation Webhook)
// Authoritative: ESS-001D §13 (Financial Event Rule), MOD-013 §5.5 (Financial Flow State Machine)
// Processes provider/bank settlement confirmations.
//
// F-11 (I-6.1): this endpoint is an OUT-OF-BAND CONFIRMATION channel, not an
// execution channel. It must not move money and must never set
// approval_status=EXECUTED directly: execution (contract gate, ledger entries,
// escrow advance) is owned exclusively by public.execute_settlement() via the
// authorized settlement endpoint. The webhook only:
//   * verifies a mandatory HMAC signature and timestamp freshness (fail closed),
//   * records idempotency,
//   * acknowledges a settlement that the authorized path already EXECUTED, or
//     reports 409 when the provider claims completion for a settlement that has
//     not been executed through the authoritative path,
//   * records a provider FAILURE only when the settlement is not already EXECUTED.

import { NextRequest, NextResponse } from 'next/server';
import { resolveCorrelationId, createCorrelationContext } from '@/shared/standards/correlation-id-propagation';
import { wrapInContractFramework } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';

const WEBHOOK_SECRET = process.env.WEBHOOK_SECRET;
const MAX_TIMESTAMP_SKEW_MS = 5 * 60 * 1000;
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

// In-memory deduplication cache
interface StoredSettlementEvent {
  settlementId: string;
  status: string;
  processedAt: string;
}

const settlementEventCache = new Map<string, StoredSettlementEvent>();
const MAX_CACHE_ENTRIES = 10000;

function isDuplicateSettlementEvent(eventId: string): boolean {
  return settlementEventCache.has(eventId);
}

function storeProcessedSettlement(eventId: string, settlementId: string, status: string): void {
  if (settlementEventCache.size >= MAX_CACHE_ENTRIES) {
    settlementEventCache.clear();
  }
  settlementEventCache.set(eventId, { settlementId, status, processedAt: new Date().toISOString() });
}

interface ServiceRoleRestResult {
  ok: boolean;
  status: number;
  rows: Array<Record<string, unknown>>;
}

/**
 * Minimal service-role REST helper. Used only to READ settlement state and to
 * record a provider-declared failure; never to execute a settlement.
 */
async function serviceRoleRest(
  path: string,
  init?: { method: string; body?: Record<string, unknown>; prefer?: string },
): Promise<ServiceRoleRestResult | null> {
  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!supabaseUrl || !serviceRoleKey) return null;

  const headers: Record<string, string> = {
    'Content-Type': 'application/json',
    'apikey': serviceRoleKey,
    'Authorization': `Bearer ${serviceRoleKey}`,
    'Content-Profile': 'financial_schema',
  };
  if (init?.prefer) headers['Prefer'] = init.prefer;

  const response = await fetch(`${supabaseUrl}/rest/v1/${path}`, {
    method: init?.method ?? 'GET',
    headers,
    body: init?.body ? JSON.stringify(init.body) : undefined,
  });

  let rows: Array<Record<string, unknown>> = [];
  try {
    const parsed = await response.json();
    if (Array.isArray(parsed)) rows = parsed as Array<Record<string, unknown>>;
    else if (parsed && typeof parsed === 'object') rows = [parsed as Record<string, unknown>];
  } catch {
    rows = [];
  }

  return { ok: response.ok, status: response.status, rows };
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

    // Signature is mandatory. No header, no configured secret -> reject.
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

    const settlementId = String(parsed.settlementId ?? '');
    const eventId = String(parsed.eventId ?? '');
    const status = String(parsed.status ?? '').toUpperCase();

    if (!settlementId || !UUID_PATTERN.test(settlementId)) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Missing or invalid settlementId', code: 'ERR_WEB_400' }, correlationId),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    if (!eventId) {
      return NextResponse.json(
        wrapInContractFramework({ error: 'Missing eventId', code: 'ERR_WEB_400' }, correlationId),
        { status: 400, headers: { 'x-correlation-id': correlationId } },
      );
    }

    // Replay check
    if (isDuplicateSettlementEvent(eventId)) {
      return NextResponse.json(
        wrapInContractFramework({
          processed: false,
          reason: 'idempotent_replay',
          message: 'Duplicate settlement webhook ignored.',
        }, correlationId),
        { status: 200, headers: { 'x-correlation-id': correlationId } },
      );
    }

    if (status === 'COMPLETED' || status === 'EXECUTED') {
      // Confirm, never execute. The settlement must already have been EXECUTED by
      // public.execute_settlement() through the authorized route (contract gate +
      // ledger + escrow). A webhook cannot substitute for that execution.
      const current = await serviceRoleRest(
        `settlement_requests?id=eq.${encodeURIComponent(settlementId)}&select=id,approval_status`,
      );

      if (!current) {
        return NextResponse.json(
          wrapInContractFramework({ error: 'Settlement confirmation unavailable: service role not configured', code: 'ERR_WEB_503' }, correlationId),
          { status: 503, headers: { 'x-correlation-id': correlationId } },
        );
      }

      if (!current.ok) {
        return NextResponse.json(
          wrapInContractFramework({ error: 'Unable to read settlement state', code: 'ERR_WEB_502' }, correlationId),
          { status: 502, headers: { 'x-correlation-id': correlationId } },
        );
      }

      const settlement = current.rows[0];
      if (!settlement) {
        return NextResponse.json(
          wrapInContractFramework({ error: `Settlement ${settlementId} not found`, code: 'ERR_WEB_404' }, correlationId),
          { status: 404, headers: { 'x-correlation-id': correlationId } },
        );
      }

      if (settlement.approval_status !== 'EXECUTED') {
        return NextResponse.json(
          wrapInContractFramework({
            error: 'Settlement is not EXECUTED through the authoritative execution path; webhook cannot execute it',
            code: 'ERR_WEB_409',
            approvalStatus: settlement.approval_status,
          }, correlationId),
          { status: 409, headers: { 'x-correlation-id': correlationId } },
        );
      }

      storeProcessedSettlement(eventId, settlementId, 'EXECUTED');

      return NextResponse.json(
        wrapInContractFramework({
          processed: true,
          eventType: 'settlement_confirmation',
          settlementId,
          approvalStatus: 'EXECUTED',
          message: 'Settlement confirmation acknowledged for an already-executed settlement.',
        }, correlationId),
        { status: 200, headers: { 'x-correlation-id': correlationId } },
      );
    }

    if (status === 'FAILED') {
      // A provider failure is not a financial execution. It is recorded only when
      // the settlement is not already EXECUTED (guard is enforced in the filter).
      const updated = await serviceRoleRest(
        `settlement_requests?id=eq.${encodeURIComponent(settlementId)}&approval_status=neq.EXECUTED`,
        {
          method: 'PATCH',
          prefer: 'return=representation',
          body: {
            approval_status: 'FAILED',
            failure_reason: String(parsed.failureReason ?? 'Provider reported failure'),
          },
        },
      );

      if (!updated) {
        return NextResponse.json(
          wrapInContractFramework({ error: 'Settlement failure recording unavailable: service role not configured', code: 'ERR_WEB_503' }, correlationId),
          { status: 503, headers: { 'x-correlation-id': correlationId } },
        );
      }

      if (!updated.ok) {
        console.error('[SettlementWebhook] Failed to record settlement failure:', updated.status);
        return NextResponse.json(
          wrapInContractFramework({ error: 'Unable to record settlement failure', code: 'ERR_WEB_502' }, correlationId),
          { status: 502, headers: { 'x-correlation-id': correlationId } },
        );
      }

      if (updated.rows.length === 0) {
        return NextResponse.json(
          wrapInContractFramework({
            error: 'Settlement is already EXECUTED; a provider failure cannot be recorded against it',
            code: 'ERR_WEB_409',
          }, correlationId),
          { status: 409, headers: { 'x-correlation-id': correlationId } },
        );
      }

      storeProcessedSettlement(eventId, settlementId, 'FAILED');

      return NextResponse.json(
        wrapInContractFramework({
          processed: true,
          eventType: 'settlement_failure',
          settlementId,
          failureReason: String(parsed.failureReason ?? 'Provider reported failure'),
          message: 'Settlement failure recorded (no financial effect).',
        }, correlationId),
        { status: 200, headers: { 'x-correlation-id': correlationId } },
      );
    }

    return NextResponse.json(
      wrapInContractFramework({ error: `Unsupported status: ${status}`, code: 'ERR_WEB_400' }, correlationId),
      { status: 400, headers: { 'x-correlation-id': correlationId } },
    );
  } catch (error) {
    console.error('[SettlementWebhook] Error:', error);
    return NextResponse.json(
      wrapInContractFramework({ error: 'Internal server error', code: 'ERR_WEB_500' }, correlationId),
      { status: 500, headers: { 'x-correlation-id': correlationId } },
    );
  }
}

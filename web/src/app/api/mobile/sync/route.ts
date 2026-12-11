// NexCargo I-8 Stage D - WP-4 offline synchronisation endpoint.
// POST /api/mobile/sync
//
// Accepts a bounded batch of client-captured GPS samples that were queued while the
// device was offline. Authentication is mandatory; the service resolves the Driver's
// active assignment and Transporter ownership under the caller's own session, and the
// database INSERT boundary independently enforces the same rules.
//
// The response is per item, so a client can discard accepted/duplicate items, surface
// permanent rejections and retry only the RETRYABLE ones. Nothing here bypasses the
// MOD-003 state machine, creates a second telemetry pipeline or writes tracking state.

import { NextRequest, NextResponse } from 'next/server';
import { OfflineSyncService } from '@/modules/mod-003-tracking/application/services/offline-sync-service';
import { assertApiAuth, authDenialResponse } from '@/lib/supabase/api-auth';

const MAX_BATCH_SIZE = 500;

export async function POST(request: NextRequest) {
  try {
    const auth = await assertApiAuth(request);

    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return NextResponse.json(
        { error: 'validation_error', message: 'Request body must be valid JSON' },
        { status: 400 },
      );
    }

    const record = (body ?? {}) as Record<string, unknown>;
    const items = Array.isArray(record.items)
      ? record.items
      : Array.isArray(record.events)
        ? record.events
        : null;

    if (!items) {
      return NextResponse.json(
        { error: 'validation_error', message: 'items (or events) must be an array' },
        { status: 400 },
      );
    }

    if (items.length === 0) {
      return NextResponse.json(
        { error: 'validation_error', message: 'The sync batch must contain at least one item' },
        { status: 400 },
      );
    }

    if (items.length > MAX_BATCH_SIZE) {
      return NextResponse.json(
        { error: 'validation_error', message: `A sync batch may contain at most ${MAX_BATCH_SIZE} items` },
        { status: 400 },
      );
    }

    const summary = await new OfflineSyncService().syncBatch(auth.userId, items);

    return NextResponse.json(
      {
        success: true,
        data: summary,
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) {
      return denial;
    }

    console.error('[MobileSync] Error:', error);
    return NextResponse.json(
      { error: 'internal_error', message: 'Offline sync could not be processed' },
      { status: 500 },
    );
  }
}

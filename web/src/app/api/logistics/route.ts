// NexCargo I-8 Stage D - WP-6 logistics operations API.
// GET /api/logistics
//
// Lists the canonical shipment records visible to the authenticated caller. A
// shipment is created exactly once from a confirmed booking/contract and its
// authoritative MOD-003 tracking record (migration 109). Row visibility is decided
// by RLS: shipper, transporter, delegated operational reader or governance role.
//
// This route is read-only. Lifecycle transitions stay on the existing MOD-003
// tracking status endpoint, which re-validates the state machine and Transporter
// ownership; nothing here can set an arbitrary status or expose financial state.

import { NextRequest, NextResponse } from 'next/server';
import { LogisticsOperationsService } from '@/modules/mod-003-tracking/application/services/logistics-operations-service';
import { assertApiAuth, authDenialResponse } from '@/lib/supabase/api-auth';

export async function GET(request: NextRequest) {
  try {
    await assertApiAuth(request);

    const params = request.nextUrl.searchParams;
    const status = params.get('status') ?? undefined;
    const bookingId = params.get('bookingId') ?? undefined;
    const limit = params.get('limit') ? Number(params.get('limit')) : undefined;
    const offset = params.get('offset') ? Number(params.get('offset')) : undefined;

    const shipments = await new LogisticsOperationsService().listShipments({
      status,
      bookingId,
      limit: Number.isFinite(limit) ? limit : undefined,
      offset: Number.isFinite(offset) ? offset : undefined,
    });

    return NextResponse.json(
      {
        success: true,
        data: { shipments },
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;

    console.error('[Logistics] List error:', error);
    return NextResponse.json(
      { error: 'internal_error', message: 'Shipments could not be listed' },
      { status: 500 },
    );
  }
}

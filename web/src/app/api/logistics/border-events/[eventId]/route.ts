// NexCargo I-8 Stage E - WP-7 border transition observation.
// PATCH /api/logistics/border-events/[eventId]
//
// Adds or corrects an operational observation on a geofence-detected crossing.
// The crossing itself is never fabricated: the row must already exist from the
// WP-3 GPS/geofence pipeline. record_border_transition_status() enforces that the
// caller is the assigned Driver, the booking Transporter or governance, and the
// append-only trigger in migration 111 records every change.

import { NextRequest, NextResponse } from 'next/server';
import { RegionalOperationsService } from '@/modules/mod-009-regional/application/services/regional-operations-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

export async function PATCH(
  request: NextRequest,
  { params }: { params: Promise<{ eventId: string }> },
) {
  try {
    await assertApiAuthorization(request, 'border_record', 'update');
    const { eventId } = await params;
    const body = (await request.json().catch(() => ({}))) as {
      validationStatus?: string;
      clearanceStatus?: string;
      delayMinutes?: number;
      fromRegionId?: string;
      toRegionId?: string;
      notes?: string;
    };

    if (!eventId) {
      return NextResponse.json({ error: 'validation_error', message: 'Border event id is required' }, { status: 400 });
    }

    const result = await new RegionalOperationsService().recordBorderStatus({
      borderEventId: eventId,
      validationStatus: body.validationStatus,
      clearanceStatus: body.clearanceStatus,
      delayMinutes: body.delayMinutes,
      fromRegionId: body.fromRegionId,
      toRegionId: body.toRegionId,
      notes: body.notes,
    });

    return NextResponse.json(
      {
        success: true,
        data: { borderEvent: result },
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const message = error instanceof Error ? error.message : 'Border observation failed';
    if (/INVALID_|NOT_FOUND|FORBIDDEN|UNAUTHORIZED|DISTINCT/.test(message)) {
      const status = /NOT_FOUND/.test(message) ? 404 : /FORBIDDEN|UNAUTHORIZED/.test(message) ? 403 : 400;
      return NextResponse.json({ error: 'rejected', message }, { status });
    }
    console.error('[Regional] Border observation error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Border observation could not be recorded' }, { status: 500 });
  }
}

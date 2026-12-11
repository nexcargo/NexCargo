// NexCargo I-8 Stage E - WP-7 shipment regional context.
// GET /api/logistics/[id]/regional
//
// Returns the shipment's advisory corridor, its geofence-detected border
// transitions (with the append-only decision history) and its compliance
// evidence. Nothing here is a customs or legal determination.

import { NextRequest, NextResponse } from 'next/server';
import { LogisticsOperationsService } from '@/modules/mod-003-tracking/application/services/logistics-operations-service';
import { RegionalOperationsService } from '@/modules/mod-009-regional/application/services/regional-operations-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'regional_read', 'read');
    const { id } = await params;
    if (!id) {
      return NextResponse.json({ error: 'validation_error', message: 'Shipment id is required' }, { status: 400 });
    }

    const shipment = await new LogisticsOperationsService().getShipment(id);
    if (!shipment) {
      return NextResponse.json({ error: 'not_found', message: 'Shipment not found' }, { status: 404 });
    }

    const context = await new RegionalOperationsService().getShipmentRegionalContext(
      shipment.id,
      shipment.trackingId,
    );

    return NextResponse.json(
      {
        success: true,
        data: { shipmentId: shipment.id, ...context },
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    console.error('[Regional] Shipment context error:', error);
    return NextResponse.json(
      { error: 'internal_error', message: 'Regional context could not be read' },
      { status: 500 },
    );
  }
}

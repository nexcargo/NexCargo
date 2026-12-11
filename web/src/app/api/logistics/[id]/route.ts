// NexCargo I-8 Stage D - WP-6 logistics operations detail API.
// GET /api/logistics/[id]
//
// Returns one canonical shipment if the caller's session may see it. RLS is the
// boundary; a foreign shipment and a nonexistent one produce the same 404.

import { NextRequest, NextResponse } from 'next/server';
import { LogisticsOperationsService } from '@/modules/mod-003-tracking/application/services/logistics-operations-service';
import { assertApiAuth, authDenialResponse } from '@/lib/supabase/api-auth';

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuth(request);
    const { id } = await params;

    if (!id) {
      return NextResponse.json(
        { error: 'validation_error', message: 'Shipment id is required' },
        { status: 400 },
      );
    }

    const shipment = await new LogisticsOperationsService().getShipment(id);
    if (!shipment) {
      return NextResponse.json(
        { error: 'not_found', message: 'Shipment not found' },
        { status: 404 },
      );
    }

    return NextResponse.json(
      {
        success: true,
        data: { shipment },
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;

    console.error('[Logistics] Detail error:', error);
    return NextResponse.json(
      { error: 'internal_error', message: 'Shipment could not be read' },
      { status: 500 },
    );
  }
}

// NexCargo I-8 Stage E - WP-7 MOD-009 advisory corridors.
// GET /api/logistics/corridors
//
// Corridors are advisory routing references. Listing them does not assign a
// shipment, optimise a route or imply a border crossing occurred.

import { NextRequest, NextResponse } from 'next/server';
import { RegionalOperationsService } from '@/modules/mod-009-regional/application/services/regional-operations-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

export async function GET(request: NextRequest) {
  try {
    await assertApiAuthorization(request, 'regional_read', 'read');
    const corridors = await new RegionalOperationsService().listCorridors();
    return NextResponse.json(
      {
        success: true,
        data: { corridors },
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    console.error('[Regional] Corridor list error:', error);
    return NextResponse.json(
      { error: 'internal_error', message: 'Corridors could not be read' },
      { status: 500 },
    );
  }
}

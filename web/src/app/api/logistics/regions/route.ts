// NexCargo I-8 Stage E - WP-7 MOD-009 reference data.
// GET /api/logistics/regions
//
// Advisory country-level reference data. Read-only; administration stays
// governance-owned. The query runs under the caller's session and RLS on
// logistics_schema.regions is the visibility boundary. A missing privilege grant
// cannot silently return an empty list: the repository raises on a database error.

import { NextRequest, NextResponse } from 'next/server';
import { RegionalOperationsService } from '@/modules/mod-009-regional/application/services/regional-operations-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

export async function GET(request: NextRequest) {
  try {
    await assertApiAuthorization(request, 'regional_read', 'read');
    const regions = await new RegionalOperationsService().listRegions();
    return NextResponse.json(
      {
        success: true,
        data: { regions },
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    console.error('[Regional] Region list error:', error);
    return NextResponse.json(
      { error: 'internal_error', message: 'Regions could not be read' },
      { status: 500 },
    );
  }
}

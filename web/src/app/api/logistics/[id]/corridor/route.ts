// NexCargo I-8 Stage E - WP-7 advisory corridor assignment.
// POST /api/logistics/[id]/corridor
//
// The database function assign_shipment_corridor() re-checks that the caller is a
// shipment party (or governance) and that the corridor is active. Assignment is
// user-confirmed per MOD-009 section 7.3 and never changes the tracking lifecycle.

import { NextRequest, NextResponse } from 'next/server';
import { RegionalOperationsService } from '@/modules/mod-009-regional/application/services/regional-operations-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  const correlationId = crypto.randomUUID();
  try {
    await assertApiAuthorization(request, 'regional_assign', 'create');
    const { id } = await params;
    const body = (await request.json().catch(() => ({}))) as {
      corridorId?: string;
      method?: string;
    };

    if (!id || !body.corridorId) {
      return NextResponse.json(
        { error: 'validation_error', message: 'Shipment id and corridorId are required' },
        { status: 400 },
      );
    }

    const assignment = await new RegionalOperationsService().assignCorridor(
      id,
      body.corridorId,
      body.method ?? 'USER_CONFIRMED',
    );

    return NextResponse.json(
      { success: true, data: { assignment }, meta: { timestamp: new Date().toISOString(), correlationId } },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const message = error instanceof Error ? error.message : 'Corridor assignment failed';
    if (/INVALID_|NOT_FOUND|FORBIDDEN|UNAUTHORIZED/.test(message)) {
      const status = /NOT_FOUND/.test(message) ? 404 : /FORBIDDEN|UNAUTHORIZED/.test(message) ? 403 : 400;
      return NextResponse.json({ error: 'rejected', message }, { status });
    }
    console.error('[Regional] Corridor assignment error:', error);
    return NextResponse.json(
      { error: 'internal_error', message: 'Corridor could not be assigned' },
      { status: 500 },
    );
  }
}

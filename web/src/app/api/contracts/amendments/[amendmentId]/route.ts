// NexCargo I-8 Stage E - WP-8 amendment decision.
// PATCH /api/contracts/amendments/[amendmentId]
//
// Only the counterparty to the proposing party may decide. Approval advances the
// contract version and records the delta; rejection closes the amendment without
// touching signed terms. The database function enforces both rules.

import { NextRequest, NextResponse } from 'next/server';
import { ShipmentManagementService } from '@/modules/mod-002-booking/application/services/shipment-management-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

function rejection(error: unknown): NextResponse | null {
  const message = error instanceof Error ? error.message : '';
  if (!message) return null;
  if (/NOT_FOUND/.test(message)) return NextResponse.json({ error: 'not_found', message }, { status: 404 });
  if (/FORBIDDEN|UNAUTHORIZED/.test(message)) return NextResponse.json({ error: 'forbidden', message }, { status: 403 });
  if (/INVALID_|ALREADY_|NOT_ACTIVE/.test(message)) {
    return NextResponse.json({ error: 'rejected', message }, { status: 400 });
  }
  return null;
}

export async function PATCH(
  request: NextRequest,
  { params }: { params: Promise<{ amendmentId: string }> },
) {
  try {
    await assertApiAuthorization(request, 'contract_amend', 'update');
    const { amendmentId } = await params;
    const body = (await request.json().catch(() => ({}))) as {
      decision?: string;
      notes?: string;
    };
    if (!body.decision) {
      return NextResponse.json({ error: 'validation_error', message: 'decision is required' }, { status: 400 });
    }
    const amendment = await new ShipmentManagementService().decideAmendment(
      amendmentId,
      body.decision,
      body.notes,
    );
    return NextResponse.json(
      { success: true, data: { amendment }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Contracts] Amendment decision error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Amendment could not be decided' }, { status: 500 });
  }
}

// NexCargo I-8 Stage E - WP-8 negotiation offer decision.
// POST /api/negotiations/[id]/decide
//
// The counterparty accepts or rejects a specific offer version. The offeror cannot
// decide its own offer, and an accepted negotiation records the chosen version
// without creating a booking.

import { NextRequest, NextResponse } from 'next/server';
import { ShipmentManagementService } from '@/modules/mod-002-booking/application/services/shipment-management-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

function rejection(error: unknown): NextResponse | null {
  const message = error instanceof Error ? error.message : '';
  if (!message) return null;
  if (/NOT_FOUND/.test(message)) return NextResponse.json({ error: 'not_found', message }, { status: 404 });
  if (/FORBIDDEN|UNAUTHORIZED/.test(message)) return NextResponse.json({ error: 'forbidden', message }, { status: 403 });
  if (/INVALID_|ALREADY_|EXPIRED|CLOSED/.test(message)) {
    return NextResponse.json({ error: 'rejected', message }, { status: 400 });
  }
  return null;
}

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'negotiation', 'update');
    const { id } = await params;
    const body = (await request.json().catch(() => ({}))) as {
      offerId?: string;
      decision?: string;
    };
    if (!body.offerId || !body.decision) {
      return NextResponse.json(
        { error: 'validation_error', message: 'offerId and decision are required' },
        { status: 400 },
      );
    }
    const decision = await new ShipmentManagementService().decideOffer(id, body.offerId, body.decision);
    return NextResponse.json(
      { success: true, data: { decision }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Negotiation] Decision error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Offer could not be decided' }, { status: 500 });
  }
}

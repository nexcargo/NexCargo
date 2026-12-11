// NexCargo I-8 Stage E - WP-8 negotiation offer submission.
// POST /api/negotiations/[id]/offers
//
// Creates an immutable offer/counter-offer version. The same party cannot submit
// two consecutive offers, expired threads reject writes, and only the two parties
// may participate. The database function enforces those rules.

import { NextRequest, NextResponse } from 'next/server';
import { ShipmentManagementService } from '@/modules/mod-002-booking/application/services/shipment-management-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

function rejection(error: unknown): NextResponse | null {
  const message = error instanceof Error ? error.message : '';
  if (!message) return null;
  if (/NOT_FOUND/.test(message)) return NextResponse.json({ error: 'not_found', message }, { status: 404 });
  if (/FORBIDDEN|UNAUTHORIZED/.test(message)) return NextResponse.json({ error: 'forbidden', message }, { status: 403 });
  if (/INVALID_|ALREADY_|AWAITING_|EXPIRED|CLOSED/.test(message)) {
    return NextResponse.json({ error: 'rejected', message }, { status: 400 });
  }
  return null;
}

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'negotiation', 'create');
    const { id } = await params;
    const body = (await request.json().catch(() => ({}))) as {
      price?: number;
      windows?: Record<string, unknown>;
      specialHandling?: string[];
      waitingTimeFee?: number;
      additionalServices?: string[];
      expiryTimestamp?: string;
    };
    if (body.price === undefined) {
      return NextResponse.json({ error: 'validation_error', message: 'price is required' }, { status: 400 });
    }
    const offer = await new ShipmentManagementService().submitOffer({
      negotiationId: id,
      price: body.price,
      windows: body.windows,
      specialHandling: body.specialHandling,
      waitingTimeFee: body.waitingTimeFee,
      additionalServices: body.additionalServices,
      expiryTimestamp: body.expiryTimestamp,
    });
    return NextResponse.json(
      { success: true, data: { offer }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 201 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Negotiation] Offer error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Offer could not be submitted' }, { status: 500 });
  }
}

// NexCargo I-8 Stage E - WP-8 pre-booking negotiation.
// GET  /api/negotiations?listingId=  - negotiation threads visible to the caller
// POST /api/negotiations             - open a thread between a listing Shipper and a Transporter
//
// Negotiation is pre-booking. Acceptance is recorded on the thread and does not
// create a booking; the normal listing/offer/booking flow remains the authority.

import { NextRequest, NextResponse } from 'next/server';
import { ShipmentManagementService } from '@/modules/mod-002-booking/application/services/shipment-management-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

function rejection(error: unknown): NextResponse | null {
  const message = error instanceof Error ? error.message : '';
  if (!message) return null;
  if (/NOT_FOUND/.test(message)) return NextResponse.json({ error: 'not_found', message }, { status: 404 });
  if (/FORBIDDEN|UNAUTHORIZED/.test(message)) return NextResponse.json({ error: 'forbidden', message }, { status: 403 });
  if (/INVALID_|ALREADY_|NOT_ELIGIBLE|EXPIRED|CLOSED/.test(message)) {
    return NextResponse.json({ error: 'rejected', message }, { status: 400 });
  }
  return null;
}

export async function GET(request: NextRequest) {
  try {
    await assertApiAuthorization(request, 'negotiation', 'read');
    const listingId = request.nextUrl.searchParams.get('listingId') ?? undefined;
    const negotiations = await new ShipmentManagementService().listNegotiations(listingId);
    return NextResponse.json(
      { success: true, data: { negotiations }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Negotiation] List error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Negotiations could not be read' }, { status: 500 });
  }
}

export async function POST(request: NextRequest) {
  try {
    await assertApiAuthorization(request, 'negotiation', 'create');
    const body = (await request.json().catch(() => ({}))) as {
      listingId?: string;
      transporterId?: string;
      expiryTimestamp?: string;
    };
    if (!body.listingId || !body.transporterId) {
      return NextResponse.json(
        { error: 'validation_error', message: 'listingId and transporterId are required' },
        { status: 400 },
      );
    }
    const negotiation = await new ShipmentManagementService().openNegotiation(
      body.listingId,
      body.transporterId,
      body.expiryTimestamp,
    );
    return NextResponse.json(
      { success: true, data: { negotiation }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 201 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Negotiation] Open error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Negotiation could not be opened' }, { status: 500 });
  }
}

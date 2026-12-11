// NexCargo I-8 Stage E - WP-8 contract amendments.
// GET  /api/contracts/[id]/amendments  - versioned amendment history
// POST /api/contracts/[id]/amendments  - a contract party proposes an amendment
//
// Signed contract terms are never overwritten. An approved amendment is an
// immutable delta that advances the contract version on counterparty approval.

import { NextRequest, NextResponse } from 'next/server';
import { ShipmentManagementService } from '@/modules/mod-002-booking/application/services/shipment-management-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

function rejection(error: unknown): NextResponse | null {
  const message = error instanceof Error ? error.message : '';
  if (!message) return null;
  if (/NOT_FOUND/.test(message)) return NextResponse.json({ error: 'not_found', message }, { status: 404 });
  if (/FORBIDDEN|UNAUTHORIZED/.test(message)) return NextResponse.json({ error: 'forbidden', message }, { status: 403 });
  if (/INVALID_|ALREADY_|NOT_ACTIVE|NOT_ELIGIBLE/.test(message)) {
    return NextResponse.json({ error: 'rejected', message }, { status: 400 });
  }
  return null;
}

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'contract_amend', 'read');
    const { id } = await params;
    const amendments = await new ShipmentManagementService().listAmendments(id);
    return NextResponse.json(
      { success: true, data: { amendments }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Contracts] Amendment list error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Amendments could not be read' }, { status: 500 });
  }
}

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'contract_amend', 'create');
    const { id } = await params;
    const body = (await request.json().catch(() => ({}))) as {
      changeType?: string;
      changePayload?: Record<string, unknown>;
    };
    if (!body.changeType || !body.changePayload) {
      return NextResponse.json(
        { error: 'validation_error', message: 'changeType and changePayload are required' },
        { status: 400 },
      );
    }
    const amendment = await new ShipmentManagementService().proposeAmendment(
      id,
      body.changeType,
      body.changePayload,
    );
    return NextResponse.json(
      { success: true, data: { amendment }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 201 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Contracts] Amendment propose error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Amendment could not be proposed' }, { status: 500 });
  }
}

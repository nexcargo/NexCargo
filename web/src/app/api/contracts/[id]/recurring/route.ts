// NexCargo I-8 Stage E - WP-8 recurring contract schedules.
// GET  /api/contracts/[id]/recurring  - schedules for a parent contract
// POST /api/contracts/[id]/recurring  - Shipper creates a recurring schedule
//
// Each period generates an independent child listing. Generation never creates a
// booking or shipment directly; MOD-001/MOD-002 remain the booking authority.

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

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'contract_recurring', 'read');
    const { id } = await params;
    const recurring = await new ShipmentManagementService().listRecurring(id);
    return NextResponse.json(
      { success: true, data: { recurring }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Contracts] Recurring list error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Recurring schedules could not be read' }, { status: 500 });
  }
}

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'contract_recurring', 'create');
    const { id } = await params;
    const body = (await request.json().catch(() => ({}))) as {
      frequency?: string;
      intervalCount?: number;
      startAt?: string;
      listingTemplate?: Record<string, unknown>;
      trackingObligation?: Record<string, unknown>;
    };
    if (!body.frequency || !body.intervalCount || !body.startAt || !body.listingTemplate) {
      return NextResponse.json(
        { error: 'validation_error', message: 'frequency, intervalCount, startAt and listingTemplate are required' },
        { status: 400 },
      );
    }
    const recurring = await new ShipmentManagementService().createRecurring({
      parentContractId: id,
      frequency: body.frequency,
      intervalCount: body.intervalCount,
      startAt: body.startAt,
      listingTemplate: body.listingTemplate,
      trackingObligation: body.trackingObligation,
    });
    return NextResponse.json(
      { success: true, data: { recurring }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 201 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Contracts] Recurring create error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Recurring schedule could not be created' }, { status: 500 });
  }
}

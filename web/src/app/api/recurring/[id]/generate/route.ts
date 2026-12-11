// NexCargo I-8 Stage E - WP-8 recurring listing generation.
// GET  /api/recurring/[id]/generate  - generation ledger for the schedule
// POST /api/recurring/[id]/generate  - generate the next child listing (idempotent per period)
//
// A repeated call for the same period is rejected by the unique
// (recurring_contract_id, period_key) ledger, so retries cannot duplicate listings.

import { NextRequest, NextResponse } from 'next/server';
import { ShipmentManagementService } from '@/modules/mod-002-booking/application/services/shipment-management-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

function rejection(error: unknown): NextResponse | null {
  const message = error instanceof Error ? error.message : '';
  if (!message) return null;
  if (/NOT_FOUND/.test(message)) return NextResponse.json({ error: 'not_found', message }, { status: 404 });
  if (/FORBIDDEN|UNAUTHORIZED/.test(message)) return NextResponse.json({ error: 'forbidden', message }, { status: 403 });
  if (/INVALID_|ALREADY_|NOT_ACTIVE/.test(message)) {
    return NextResponse.json({ error: 'rejected', message }, { status: 409 });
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
    const generations = await new ShipmentManagementService().listRecurringGenerations(id);
    return NextResponse.json(
      { success: true, data: { generations }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Recurring] Generation list error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Generations could not be read' }, { status: 500 });
  }
}

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'contract_recurring', 'create');
    const { id } = await params;
    const body = (await request.json().catch(() => ({}))) as { periodKey?: string };
    const generation = await new ShipmentManagementService().generateRecurring(id, body.periodKey);
    return NextResponse.json(
      { success: true, data: { generation }, meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() } },
      { status: 201 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const rej = rejection(error);
    if (rej) return rej;
    console.error('[Recurring] Generation error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Listing could not be generated' }, { status: 500 });
  }
}

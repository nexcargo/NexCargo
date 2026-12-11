// NexCargo I-8 Stage E - WP-7 shipment compliance evidence.
// GET  /api/logistics/[id]/compliance  - list advisory checks for a shipment
// POST /api/logistics/[id]/compliance  - governance records an advisory observation
//
// A PASSED check is a recorded observation. It is not customs clearance, a legal
// approval or an authorization to move cargo. The platform never executes customs.

import { NextRequest, NextResponse } from 'next/server';
import { LogisticsOperationsService } from '@/modules/mod-003-tracking/application/services/logistics-operations-service';
import { RegionalOperationsService } from '@/modules/mod-009-regional/application/services/regional-operations-service';
import { assertApiAuthorization, authDenialResponse } from '@/lib/supabase/api-auth';

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'regional_read', 'read');
    const { id } = await params;
    const shipment = id ? await new LogisticsOperationsService().getShipment(id) : null;
    if (!shipment) {
      return NextResponse.json({ error: 'not_found', message: 'Shipment not found' }, { status: 404 });
    }
    const context = await new RegionalOperationsService().getShipmentRegionalContext(shipment.id, shipment.trackingId);
    return NextResponse.json(
      {
        success: true,
        data: { complianceChecks: context.complianceChecks },
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 200 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    console.error('[Regional] Compliance list error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Compliance checks could not be read' }, { status: 500 });
  }
}

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  try {
    await assertApiAuthorization(request, 'compliance_record', 'create');
    const { id } = await params;
    const body = (await request.json().catch(() => ({}))) as {
      checkpointType?: string;
      status?: string;
      requiredDocuments?: string[];
      findings?: Record<string, unknown>;
      notes?: string;
    };

    if (!id || !body.checkpointType || !body.status) {
      return NextResponse.json(
        { error: 'validation_error', message: 'Shipment id, checkpointType and status are required' },
        { status: 400 },
      );
    }

    const check = await new RegionalOperationsService().recordComplianceCheck({
      shipmentId: id,
      checkpointType: body.checkpointType,
      status: body.status,
      requiredDocuments: body.requiredDocuments,
      findings: body.findings,
      notes: body.notes,
    });

    return NextResponse.json(
      {
        success: true,
        data: { complianceCheck: check },
        meta: { timestamp: new Date().toISOString(), correlationId: crypto.randomUUID() },
      },
      { status: 201 },
    );
  } catch (error) {
    const denial = authDenialResponse(error);
    if (denial) return denial;
    const message = error instanceof Error ? error.message : 'Compliance check failed';
    if (/INVALID_|NOT_FOUND|FORBIDDEN|UNAUTHORIZED/.test(message)) {
      const status = /NOT_FOUND/.test(message) ? 404 : /FORBIDDEN|UNAUTHORIZED/.test(message) ? 403 : 400;
      return NextResponse.json({ error: 'rejected', message }, { status });
    }
    console.error('[Regional] Compliance record error:', error);
    return NextResponse.json({ error: 'internal_error', message: 'Compliance check could not be recorded' }, { status: 500 });
  }
}

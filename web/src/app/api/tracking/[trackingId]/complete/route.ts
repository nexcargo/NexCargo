// NexCargo MOD-003 — Tracking Completion Route (I-6.1 / F-05)
// POST /api/tracking/[trackingId]/complete
//
// Explicit completion endpoint. POD verification stays a distinct authority
// boundary (F-I5-02: approval never completes the shipment); completion is
// requested separately here and is performed contract-first by
// TrackingOrchestratorService via PodSubmissionService.completeAfterPODVVerification.
//
// Body: { podId: string } — the VERIFIED POD authorizing completion.
//
// The database remains authoritative: public.complete_contract_with_tracking()
// re-validates the caller, both party acceptances, the DELIVERED tracking record
// and the verified POD, then completes the contract and the tracking record in
// one transaction.

import { NextRequest, NextResponse } from 'next/server';
import { PodSubmissionService } from '@/modules/mod-003-tracking/application/services/pod-submission-service';
import { ValidationError } from '@/shared/errors/app-errors';
import { assertApiAuthorization } from '@/lib/supabase/api-auth';

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ trackingId: string }> },
) {
  try {
    // Completion is a lifecycle transition owned by the Transporter/platform, not
    // by an assigned driver. The matrix authorization used by the status route
    // already excludes role-less driver accounts.
    await assertApiAuthorization(request, 'tracking_status', 'status_update');

    const { trackingId } = await params;
    if (!trackingId || typeof trackingId !== 'string') {
      return NextResponse.json(
        { error: 'validation_error', message: 'trackingId is required' },
        { status: 400 },
      );
    }

    const body = (await request.json()) as Record<string, unknown>;
    const podId = typeof body.podId === 'string' ? body.podId : '';
    if (!podId) {
      return NextResponse.json(
        { error: 'validation_error', message: 'podId is required' },
        { status: 400 },
      );
    }

    const podService = new PodSubmissionService();
    await podService.completeAfterPODVVerification(podId, trackingId);

    return NextResponse.json({ success: true, trackingId, status: 'COMPLETED' });
  } catch (error) {
    console.error('[TrackingComplete] Error:', error);

    if (error instanceof ValidationError) {
      return NextResponse.json(
        { error: 'validation_error', message: error.message, details: error.details },
        { status: 409 },
      );
    }

    if (error instanceof Error && error.message.startsWith('FORBIDDEN')) {
      return NextResponse.json(
        { error: 'forbidden', message: error.message },
        { status: 403 },
      );
    }

    if (error instanceof Error && error.message === 'UNAUTHORIZED') {
      return NextResponse.json(
        { error: 'unauthorized', message: 'Authentication required' },
        { status: 401 },
      );
    }

    return NextResponse.json(
      { error: 'internal_error', message: 'Failed to complete tracking' },
      { status: 500 },
    );
  }
}

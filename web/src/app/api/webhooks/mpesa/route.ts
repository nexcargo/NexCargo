// NexCargo — legacy M-Pesa mock webhook endpoint (DISABLED in I-7.2.1)
//
// This route previously accepted a hard-coded mock secret and returned
// "Payment confirmed" without writing to the database. That is a false
// financial success, so the endpoint is now permanently disabled.
//
// All payment callbacks must use POST /api/webhooks/payment, which verifies
// the configured HMAC secret and invokes the authoritative
// public.confirm_payment_via_webhook() function via the service-role client.

import { NextRequest, NextResponse } from 'next/server';

export async function POST(_request: NextRequest) {
  return NextResponse.json(
    {
      eventProcessed: false,
      reason: 'legacy_webhook_disabled',
      message:
        'This mock endpoint no longer processes payments. Use POST /api/webhooks/payment.',
    },
    { status: 410 },
  );
}

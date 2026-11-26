# NXC-I6 — Requirements Traceability Matrix (Part 2 of 3)

## I-6 Capability 2: Shipment tracking

| Requirement Source | Requirement | Implementation | Status | Gap |
|---|---|---|---|---|
| MOD-003 §4.2 | Shipment lifecycle: Created → Booked → AwaitingPickup → PickupAcknowledged → InTransit → [BorderCheckpoint] → Delivered → Completed | `tracking-state-machine.ts` VALID_TRANSITIONS matches spec exactly | Implemented & Verified | None — 521/521 tests pass, 9/9 live HTTP legs |
| MOD-003 §5.1 | State transitions must originate from recorded events | `atomic_tracking_status_update` RPC persists status + event atomically | Implemented & Verified | None |
| MOD-003 §7.1 | Shipment MUST have exactly one current state | Single status column + event log; RPC is atomic | Implemented & Verified | None |
| MOD-003 §7.5 | POD mandatory before Completed (Admin exception authorises record only, not financial) | `tracking-orchestrator-service.ts:90-98` enforces VERIFIED POD before COMPLETED | Implemented & Verified | None — no Admin exception operation implemented (compliant) |

## I-6 Capability 3: POD submission and verification

| Requirement Source | Requirement | Implementation | Status | Gap |
|---|---|---|---|---|
| MOD-003 §4.6 | POD captured with signature, photos, GPS, timestamp; offline support | `pod-submission-service.ts` validates all required fields; `submissionMethod: 'ONLINE'` | Implemented | Offline POD capture (MOD-003 §4.6) not implemented |
| MOD-003 §7.5 | POD verification required before Completed; Admin exception ≠ financial approval | `verifyPOD` requires MODERATOR/ADMIN/SUPER_ADMIN via `assertApiAuthorization(request, 'pod', 'update')` | Implemented — partially verified | Transporter POD verification (A/B/C decision) deferred to LA; no Admin exception operation |
| MOD-003 §4.6 | POD records immutable once submitted | `proof_of_delivery` table with immutable columns; `verificationStatus` only mutable field | Implemented | Verified via RLS policy census (14 policies confirmed) |
| MOD-003 §939 | Verification methods: QR/OTP/Secure PIN/biometric; risk-based policy | Schema supports `verificationMethod` enum; no risk-based config implemented | Not implemented | Deferred capability — no risk-based verification policy |

**G-2 / M-2:** Transporter POD verification authority inconsistent — MODERATOR+ required per implementation, but spec allows Transporter verification (A/B/C product decision required).

**G-3 / M-3:** Offline POD capture (MOD-003 §4.6) not implemented.

---
*Next: Part 3 covering capabilities 4-6.*
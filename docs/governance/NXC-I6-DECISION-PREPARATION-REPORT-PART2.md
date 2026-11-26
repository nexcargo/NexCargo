# NEXCARGO — I-6 DECISION PREPARATION REPORT (Part 2 of 4)

Continuing from Part 1 (Executive Summary, Authority/Methodology, Documentation Reviewed, Requirements Baseline, Previous Findings Reconciliation, Capabilities 1-3).

---

## 6. DETAILED CAPABILITY-BY-CAPABILITY ASSESSMENT (Continued)

### 6.4 Capability 4: Delivery Confirmation

#### 6.4.1 Authoritative Requirements (MOD-003)

| Clause | Requirement | Implementation Evidence |
|---|---|---|
| §5.5 | DeliveryConfirmed event triggered by POD verification | `tracking-orchestrator-service.ts:90-98` checks VERIFIED POD before COMPLETED |
| §7.5 | POD mandatory before Completed | `completeAfterPODVVerification` throws if not VERIFIED |
| §8 | DELIVERY_CONFIRMED triggers contract completion | `bc-contract.ts:15-26` DeliveryConfirmedSignal (consumer-side definition) |
| §8 | TrackingCompleted event | Event model defined; no runtime emission bridge confirmed |

#### 6.4.2 Current Implementation

**Delivery Confirmation Transition:** `POST /api/tracking/[trackingId]/status` with `targetStatus=COMPLETED`
- Authorization: TRANSPORTER, DISPATCHER, MODERATOR, ADMIN, SUPER_ADMIN via matrix; driver fallback
- Driver path explicitly blocked from COMPLETED/CANCELLED targets (line 82-87)
- Orchestrator `updateTrackingStatus` validates state machine transition DELIVERED→COMPLETED
- Enforces VERIFIED POD prerequisite via `podRepo.getByTrackingId` (lines 91-98)
- Calls `atomic_tracking_status_update` RPC for atomic persistence
- Calls `markCompleted` on tracking record repository

**Persisted State:**
- `shipment_tracking_records.status` → 'COMPLETED'
- `tracking_events` records transition event
- `proof_of_delivery.verificationStatus` = 'VERIFIED' (precondition)

#### 6.4.3 Verification Evidence

| Test/Verification | Result | Evidence |
|---|---|---|
| Live HTTP legs | **VERIFIED** | 9/9 legs (transporter session + RLS) |
| VERIFIED POD prerequisite | **VERIFIED** | throws ValidationError if no VERIFIED POD |
| State machine transition | **VERIFIED** | DELIVERED→COMPLETED allowed; others rejected |
| Driver blocked from COMPLETED | **VERIFIED** | route.ts line 82-87 returns 403 |

**Classification: IMPLEMENTED AND VERIFIED**

**Finding:** Delivery confirmation is correctly implemented as a distinct status transition requiring verified POD. No separate "delivery confirmation" API exists — it is a status transition (MOD-003 §5.5). This is compliant.

---

### 6.5 Capability 5: Contract Completion

#### 6.5.1 Authoritative Requirements (MOD-002, MOD-003)

| Clause | Requirement | Specification Source |
|---|---|---|
| §4.2 | Contract state machine: DRAFT → PENDING_APPROVAL → ACTIVE → AMENDED \| SUSPENDED \| TERMINATED → COMPLETED | MOD-002 §4.2 |
| §4.2 | Contract cannot reach COMPLETED until MOD-003 emits DeliveryConfirmed event for associated booking | MOD-002 §4.2 (line 369) |
| §5.2 | Transition to Completed triggered by MOD-003's DeliveryConfirmed | MOD-002 §5.2 (line 537) |
| §679 | Implement listener for MOD-003's DeliveryConfirmed event to transition contract to COMPLETED | MOD-002 §9/Responsibilities |
| §8 | DeliveryConfirmed event model: contractId, sourceModule='MOD-003', triggeringEvent='DeliveryConfirmed', completedAt | MOD-002 §8 (contractsigned-interface.ts:55-68) |
| §8 | MOD-003 emits DeliveryConfirmed → MOD-002 receives → ContractStatus = COMPLETED → handoff to MOD-005 | MOD-002 §8 (lines 519-527) |

#### 6.5.2 Critical Finding: Contract Completion is DEFECTIVE

**No distinct contract completion operation exists.** The following evidence demonstrates the defect:

1. **Contract entity** (`entities.ts:135-150`): Has `completedAt?: string` field — "ISO 8601 timestamp when DeliveryConfirmed received" — but no code path sets this field.

2. **Contract state machine** (`contract-state-machine.ts:29-40`): COMPLETED is defined as a terminal state with `[]` (no outgoing transitions). However, `runContractLifecycleChain()` returns states ending at ACTIVE — the comment explicitly states: "In actual implementation, MOD-003's DeliveryConfirmed triggers COMPLETED" (line 125). **No such trigger is implemented.**

3. **SECDEF `accept_and_finalize_contract`** (migration 065): Creates tracking record with status=CREATED on final signature; contract acceptance_status='ACTIVE'. **Never sets contract to COMPLETED.**

4. **Tracking orchestrator** (`tracking-orchestrator-service.ts:114-117`): Marks tracking record as COMPLETED via `markCompleted(trackingId)` — **only affects tracking, not contract.**

5. **No event listener bridge exists**: MOD-003's DeliveryConfirmedSignal (`bc-contract.ts:15-26`) is defined but **no consumer code listens for it** and transitions the contract to COMPLETED. The `contractsigned-interface.ts` ContractCompletedInput interface is consumer-side only (lines 55-68).

6. **No API route exists** for contract completion. No `PATCH /api/contracts/[id]/complete` or equivalent.

#### 6.5.3 State Transition Comparison

| Aspect | Tracking Completion | Delivery Confirmation | Contract Completion | Settlement Completion |
|---|---|---|---|---|
| **Business Meaning** | Shipment physically delivered | POD verified → shipment marked complete | Contractual obligations fulfilled | Financial escrow released |
| **State Field** | `shipment_tracking_records.status=COMPLETED` | Same transition (tracking DELIVERED→COMPLETED) | `logistics_schema.contracts.status=COMPLETED` | `settlement_requests.approval_status=EXECUTED` |
| **Trigger** | Tracking status transition | POD verification status=VERIFIED | DeliveryConfirmed event from MOD-003 | Settlement APPROVED → EXECUTED |
| **Actor** | Transporter/Dispatcher/MODERATOR+ | MODERATOR+ (POD verify) | System listener (not implemented) | SUPER_ADMIN (execute) |
| **API/Operation** | `POST /api/tracking/[id]/status` target=COMPLETED | Same API | **NONE** — no operation exists | `POST /api/settlements?execute=true` |
| **Persisted Record** | tracking row status=COMPLETED | Same | **NOT PERSISTED** | settlement_requests + ledger_entries |
| **Specification** | MOD-003 §5, §7.5 | MOD-003 §7.5 | MOD-002 §4.2, §5.2, §679 | MOD-013 §4.3, §5.5 |
| **Implementation** | Verified | Verified | **DEFECTIVE — not implemented** | Implemented (defective: duplicate block) |

#### 6.5.4 Relationship Analysis

| Question | Answer |
|---|---|
| Is tracking COMPLETED equivalent to contract COMPLETED? | **NO.** Tracking COMPLETED is an operational state; contract COMPLETED is a contractual/business state. They are distinct per MOD-002 §4.2. |
| Does contract COMPLETED require tracking COMPLETED? | **YES.** Per MOD-002 §5.2, contract COMPLETED is triggered by DeliveryConfirmed event (which requires POD verification → tracking COMPLETED). |
| Does settlement require contract COMPLETED? | **IMPLIED.** MOD-002 §8 shows: DeliveryConfirmed → ContractStatus=COMPLETED → Handoff to MOD-005 (Final financial settlement). Settlement trigger events include DELIVERY_CONFIRMED and POD_APPROVED. |

#### 6.5.5 Smallest Compliant Correction (Recommendation Only — Not Authorized)

| Element | Current | Required |
|---|---|---|
| Contract entity | Has `completedAt` field but no setter | Set `completedAt` when DeliveryConfirmed received |
| Contract status | No COMPLETED path | Add listener: MOD-003 DeliveryConfirmed → contract status COMPLETED |
| Event bridge | None exists | Implement MOD-003 → MOD-002 DeliveryConfirmed consumer |
| API route | No contract completion endpoint | May be needed for explicit completion trigger |
| Settlement ordering | Settlement can execute without contract completion | Ensure settlement executes after contract COMPLETED |

**Classification: IMPLEMENTED — DEFECTIVE**

---

### 6.6 Capability 6: Internal Settlement Workflow

#### 6.6.1 Authoritative Requirements (MOD-013, MOD-005, ESS-001F)

| Clause | Requirement | Implementation Evidence |
|---|---|---|
| MOD-013 §4.3 | SettlementRequestObject: escrowId, triggerEvent, requestedByModule, approvalStatus, settlementType, settlementAmount, bankExecutionReference | `settlement-execution-service.ts` field definitions match |
| MOD-013 §4.3 | requestedByModule = MOD-003 | Fallback insert hardcodes 'MOD-003' (line 307) — **SPEC-COMPLIANT** |
| MOD-013 §5.5 | State machine: PENDING → APPROVED → EXECUTED | `settlement-execution-service.ts:70-77` enforces APPROVED before execute |
| MOD-013 §5.5 | triggerEvent: PICKUP_CONFIRMED, BORDER_CROSSING, DELIVERY_CONFIRMED, POD_APPROVED | `VALID_TRIGGER_EVENTS` matches exactly |
| ESS-001F §6 | Settlement Engine: bank-validated amounts; immutable ledger entries | `execute_settlement` RPC handles authoritative amount derivation |
| ESS-001F §7 | Ledger Immutability: double-entry ledger entries | `financial_schema.ledger_entries` updated atomically |
| ESS-001F §2.1 | No Custody: NexCargo NEVER holds customer funds | Escrow held by regulated banking partners; no custody in code |
| MOD-005 | Milestone-based release instructions | triggerEvent allow-list supports milestone events |

#### 6.6.2 Current Implementation

**API Route:** `POST /api/settlements` (`web/src/app/api/settlements/route.ts`)
- **CREATE mode:** `handleCreation()` — SHIPPER or ADMIN initiates; validates escrow state (FUNDS_LOCKED, RELEASE_ELIGIBLE); calls `createRequest` RPC or fallback insert
- **APPROVE mode:** `handleApproval()` — SUPER_ADMIN only via `approve_settlement` RPC
- **EXECUTE mode:** `handleExecution()` — executes APPROVED settlement via `execute_settlement` RPC; emits `settlementCompleted` event

**Service:** `settlement-execution-service.ts` (`web/src/infrastructure/services/settlement-execution-service.ts`)
- `execute()`: Verifies settlement exists, approval_status=APPROVED, validates type/event, calls `execute_settlement` RPC
- `approveRequest()`: Calls `approve_settlement` RPC; SUPER_ADMIN enforced by RPC
- `createRequest()`: Validates escrow state, amount; calls `create_settlement_request` RPC or fallback insert

**Duplicate Validation Block (lines 68-128):**
- Lines 68-77: Approval status validation
- Lines 80-87: Settlement type validation  
- Lines 89-97: Trigger event validation
- Lines 99-108: **DUPLICATE** Approval status validation
- Lines 110-118: **DUPLICATE** Settlement type validation
- Lines 120-128: **DUPLICATE** Trigger event validation

**Hardcoded `requested_by_module: 'MOD-003'`:** Fallback insert line 307 — **SPEC-COMPLIANT** per MOD-013 §4.3 which specifies requestedByModule = MOD-003.

#### 6.6.3 Verification Evidence

| Test/Verification | Result | Evidence |
|---|---|---|
| Settlement flow tests | PASS | `mod-013-financial-infrastructure/__tests__/settlement-flow.test.ts` |
| Ledger tests | PASS | `mod-013-financial-infrastructure/__tests__/ledger-and-reconciliation.test.ts` |
| Trigger events | MATCHES SPEC | `VALID_TRIGGER_EVENTS` = PICKUP_CONFIRMED, BORDER_CROSSING, DELIVERY_CONFIRMED, POD_APPROVED |
| No custody | COMPLIANT | Escrow records held; ledger entries double-entry; no NexCargo balance storage |

#### 6.6.4 Gaps and Defects

| Gap ID | Description | Severity | Specification Reference |
|---|---|---|---|
| G-5.1 | **Duplicate validation block** in `execute()` method (lines 68-128 repeated) | LOW (cosmetic) | MOD-013 §5.5 |
| G-5.2 | **No error-context pinning** on `execute_settlement` RPC call | LOW | Error handling best practice |
| G-5.3 | `createRequest` fallback insert when RPC doesn't exist | LOW (defensive fallback) | Migration 030 adds RPC |
| G-5.4 | Settlement not ordered after contract COMPLETED | MEDIUM | MOD-002 §8 (settlement after contract completion) |

**Classification: IMPLEMENTED — DEFECTIVE** (low risk, cosmetic/redundancy; no financial correctness impact)

**Critical Finding:** The hardcoded `requested_by_module: 'MOD-003'` is **NOT a defect** — it is specification-compliant per MOD-013 §4.3 which explicitly states `requestedByModule – MOD-003`.

---

## 7. END-TO-END LIFECYCLE DIAGRAM

```
Booking Flow                      Contract Flow                     Tracking Flow              Settlement Flow
─────────                         ─────────                         ─────────              ───────────
     │                               │                                 │                          │
     ▼                               ▼                                 ▼                          ▼
+-----------+                +-------------+                    +--------------+        +--------------+
| MATCHES   | ─────────────► | CONTRACT    | ──────────────────► | TRACKING     |        | SETTLEMENT   |
| PROPOSED  |  (book_handoff)| DRAFT       | (accept_and_finalize)| CREATED      |        | REQUEST      |
+-----------+                +-------------+                    +--------------+        | PENDING      |
     │                               │                              │                 │        +--------------+
     │              First signature  │                              ▼                 ▼        │
     │              Shipper/Transporter│                        DELIVERED          │   APPROVE   │
     │                              │                         +--------------+        │   SUPER_ADMIN │
     ▼                              ▼                         | POD Submitted  |        │   (approve_) │
+-----------+                +-------------+                    | PENDING      |        │   Request)   |
| ALIGNMENT_| ───confirm────►| ACTIVE      |                    +--------------+        +------+------+
| CHECKED   |  (PATCH /bookings| Digital    |                         │                  │
+-----------+   /confirm)     | EXECUTED    |    POD Verify (MODERATOR+)│
     │                              | Contract    |                    │                  │
     │                              | Signed      |                    ▼                  ▼
     ▼                              +-------------+                    +--------------+
     │                                   │                              | SETTLEMENT   │
     │                                   ▼                              | EXECUTED     │
     │                          +-------------+                    | approval_status=EXECUTED │
     │                          | COMPLETED   |──────────────────► | ledger_entries        │
     │                          | (contract)  |   (DeliveryConfirmed| double-entry          │
     │                          | DEFECTIVE   |   event listener)  | escrow state advance  │
     │                          | Not         |                    +--------------+
     │                          | Persisted   |                          │
     ▼                          ▼                             ▼           ▼
+-------------+          +---------------+          +-------------+   +-------------+
| bookingConfirmed|       | contractSigned    |          | settlementCompleted   |
| event (C5 I1)   |       | event (C5 I1)     |          | event (C5 I1)         |
+-------------+          +---------------+          +-------------+

DEFECT: Contract COMPLETED (tracking COMPLETED ≠ contract COMPLETED)
BLOCKED: Matches privilege gap prevents PROPOSED→ACCEPTED handoff
```

### State Flow Summary

| Phase | Starting State | Resulting State | Trigger | Gap |
|---|---|---|---|---|
| 1. Match | PROPOSED | ACCEPTED | `marketplace_book_handoff` RPC | **BLOCKED** — matches privilege gap |
| 2. Booking | ALIGNMENT_CHECKED | CONFIRMED | `confirm_booking_with_contract` SECDEF | None |
| 3. Contract Creation | — | DRAFT | SECDEF creates contract row | None |
| 4. First Signature | DRAFT | num_signatories=1 | `accept_and_finalize_contract` (party 1) | None |
| 5. Second Signature | num_signatories=1 | ACTIVE + tracking CREATED | `accept_and_finalize_contract` (party 2) | None |
| 6. Tracking Progress | CREATED | BOOKED → ... → DELIVERED | `atomic_tracking_status_update` | None |
| 7. POD Submission | — | PENDING | `POST /api/tracking/[id]/pod` (Transporter) | None |
| 8. POD Verification | PENDING | VERIFIED/REJECTED | `PATCH /api/tracking/[id]/pod/[podId]/verify` (MODERATOR+) | Transporter verify deferred |
| 9. Delivery Confirmation | DELIVERED | COMPLETED | `POST /api/tracking/[id]/status` target=COMPLETED (requires VERIFIED POD) | None |
| 10. Contract Completion | ACTIVE | COMPLETED | **NO OPERATION** — DeliveryConfirmed listener missing | **DEFECTIVE** |
| 11. Settlement Request | — | PENDING | `POST /api/settlements` (SHIPPER/ADMIN) | None |
| 12. Settlement Approval | PENDING | APPROVED | `POST /api/settlements?approve=true` (SUPER_ADMIN) | None |
| 13. Settlement Execution | APPROVED | EXECUTED | `POST /api/settlements?execute=true` | Duplicate block (cosmetic) |

---

## 8. END-TO-END TRANSITION MATRIX

| # | Transition | Starting State | Resulting State | Initiating Actor | Authorization | API/Route | RPC/DB Operation | Persisted Records | Preconditions | Events | Failure Behavior | Evidence | Gap/Dependency |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| T1 | Match PROPOSED→ACCEPTED | PROPOSED | ACCEPTED | System (handoff) | SECURITY INVOKER + triad guards | `marketplace_book_handoff` | `UPDATE marketplace_schema.matches` | matches row updated; bookings row inserted | Listing PUBLISHED, Offer SUBMITTED, Match PROPOSED | None | HANDOFF_ERROR (500) | Migration 067 applied | **G-1: Matches privilege gap** (UPDATE grant missing ownership-bound policy) |
| T2 | Booking ALIGNMENT_CHECKED→CONFIRMED | ALIGNMENT_CHECKED | CONFIRMED | Shipper | `assertApiAuthorization(request, 'booking_confirm', 'update')` | `PATCH /api/bookings/[id]/confirm` | `confirm_booking_with_contract` SECDEF | bookings.status=CONFIRMED; contracts row created; contract_id linked | Booking exists; predecessor=ALIGNMENT_CHECKED; caller=shipperId | bookingConfirmed | INVALID_PREDECESSOR (409), ACCESS_DENIED (403) | Route tested | None |
| T3 | Contract DRAFT→num_signatories=1 | DRAFT | num_signatories=1 | Shipper/Transporter | Party authorization via RLS | `PATCH /api/contracts/[id]/accept` | `accept_and_finalize_contract` SECDEF | contracts.shipper_accepted_at or transporter_accepted_at | Contract exists; is_deleted=false; booking_id not null | First signature | CONTRACT_NOT_FOUND/ACCESS_DENIED (uniform) | Route + SECDEF tested | G-1.1 (both parties not verified) |
| T4 | Contract num_signatories=1→ACTIVE | num_signatories=1 | ACTIVE + tracking CREATED | Shipper/Transporter | Party authorization via RLS | `PATCH /api/contracts/[id]/accept` | `accept_and_finalize_contract` SECDEF | contracts.acceptance_status=ACTIVE; contracts.digital_signature_status=EXECUTED; shipment_tracking_records CREATED | Second signature; booking_id not null | contractSigned | CONTRACT_NOT_DRAFT (409) | Route + SECDEF tested | G-1.2, G-1.3 (idempotency, concurrency) |
| T5 | Tracking CREATED→...→DELIVERED | CREATED | DELIVERED | Transporter/Dispatcher | `assertApiAuthorization(request, 'tracking_status', 'status_update')` | `POST /api/tracking/[id]/status` | `atomic_tracking_status_update` RPC | tracking status updated; tracking_events row | Current state valid per state machine | TrackingInitialized | ValidationError (409) | 521/521 tests; 9/9 legs | None |
| T6 | POD Submission | DELIVERED | PENDING | Transporter | `assertApiAuthorization(request, 'pod_create', 'create')` + driver fallback | `POST /api/tracking/[id]/pod` | `pod_repo.create` INSERT | proof_of_delivery row (verificationStatus=PENDING) | tracking.status=DELIVERED; bookingId matches | None | 409 if not DELIVERED | 18/18 legs verified | None |
| T7 | POD Verification | PENDING | VERIFIED/REJECTED | MODERATOR+ | `assertApiAuthorization(request, 'pod', 'update')` | `PATCH /api/tracking/[id]/pod/[podId]/verify` | `pod_repo.verify` UPDATE | proof_of_delivery.verificationStatus | POD exists | None | 403 if not MODERATOR+ | 18/18 legs verified | **G-3: Transporter POD verify deferred** |
| T8 | Delivery Confirmation | DELIVERED | COMPLETED | Transporter/Dispatcher | `assertApiAuthorization(request, 'tracking_status', 'status_update')` | `POST /api/tracking/[id]/status` target=COMPLETED | `atomic_tracking_status_update` + `markCompleted` | tracking status=COMPLETED | ≥1 POD with verificationStatus=VERIFIED | None | ValidationError (409) | 9/9 legs verified | None |
| T9 | Contract Completion | ACTIVE | COMPLETED | **NO OPERATION** | **N/A** | **NONE** | **NONE** | **NOT PERSISTED** | DeliveryConfirmed event | **MISSING** | **NO OPERATION** | **NOT VERIFIED** | **G-2: Contract completion defective** |
| T10 | Settlement Request | — | PENDING | Shipper/ADMIN | `assertApiAuthorization(request, 'financial', 'create')` | `POST /api/settlements` | `create_settlement_request` RPC or fallback | settlement_requests row (PENDING) | Escrow FUNDS_LOCKED/RELEASE_ELIGIBLE; valid triggerEvent | None | 400 (invalid) | Settlement flow tests | None |
| T11 | Settlement Approval | PENDING | APPROVED | SUPER_ADMIN | `assertApiAuthorization` via RPC | `POST /api/settlements?approve=true` | `approve_settlement` SECDEF | settlement_requests.approval_status=APPROVED | Settlement exists; PENDING | None | ACCESS_DENIED_APPROVAL | Settlement flow tests | None |
| T12 | Settlement Execution | APPROVED | EXECUTED | System/Super Admin | `assertApiAuthorization` | `POST /api/settlements?execute=true` | `execute_settlement` SECDEF | settlement_requests.approval_status=EXECUTED; ledger_entries; escrow state advance | Settlement APPROVED | settlementCompleted | settlement_not_approved (400) | Settlement flow tests | **G-5.1: Duplicate validation block** |

**Total Transitions:** 12  
**Verified:** 8 (T2-T8, T10-T12)  
**Blocked:** 1 (T1 — matches privilege gap)  
**Defective/Not Implemented:** 1 (T9 — contract completion)
**Cosmetic Defects:** 1 (T12 — duplicate validation block)

---

## 9. CROSS-CAPABILITY CONSISTENCY AND SECURITY ANALYSIS

### 9.1 State Consistency Across Capabilities

| Entity | Field | Capability 1 | Capability 2 | Capability 3 | Capability 4 | Capability 5 | Capability 6 |
|---|---|---|---|---|---|---|---|
| `logistics_schema.contracts` | acceptance_status | DRAFT→ACTIVE | — | — | — | ACTIVE→**COMPLETED (NOT PERSISTED)** | — |
| `logistics_schema.contracts` | completedAt | null | — | — | — | **NOT SET** | — |
| `logistics_schema.shipment_tracking_records` | status | CREATED | CREATED→COMPLETED | — | DELIVERED→COMPLETED | CREATED | — |
| `proof_of_delivery` | verificationStatus | — | — | PENDING→VERIFIED | Prerequisite | — | Trigger event (POD_APPROVED) |
| `financial_schema.settlement_requests` | approval_status | — | — | — | — | — | PENDING→APPROVED→EXECUTED |

**Critical Inconsistency:** Contract `completedAt` is defined in the entity type but never populated. Contract status never reaches COMPLETED independently of tracking COMPLETED. Settlement can execute without contract completion verification.

### 9.2 Authorization Boundaries

| Transition | Authorization Layer | RLS Policy | SECDEF | Defense in Depth |
|---|---|---|---|---|
| T1 Handoff | SECURITY INVOKER | RLS on matches | Yes | Triad coherence + transporter identity |
| T2 Booking Confirm | API RBAC | RLS on bookings | Yes | Shipper-only; predecessor state check |
| T3/T4 Contract Sign | API RBAC + RLS | RLS on contracts (shipper/transporter read) | Yes | Party check before state; uniform CONTRACT_NOT_FOUND |
| T5 Tracking Update | API RBAC matrix | RLS on tracking records | Yes | Driver blocked from COMPLETED/CANCELLED |
| T6 POD Submit | API RBAC + driver fallback | RLS on proof_of_delivery INSERT | No | Booking ownership verified |
| T7 POD Verify | API RBAC (MODERATOR+) | RLS on proof_of_delivery UPDATE | No | Governance role only |
| T8 Delivery Confirm | API RBAC matrix | RLS on tracking | Yes | VERIFIED POD prerequisite |
| T9 Contract Complete | **NONE** | **NONE** | **NONE** | **NO AUTHORIZATION BOUNDARY EXISTS** |
| T10 Settlement Create | API RBAC | RLS on settlement_requests | Yes | SHIPPER/ADMIN only |
| T11 Settlement Approve | RPC (SUPER_ADMIN) | RLS on settlement_requests | Yes | SUPER_ADMIN enforced by RPC |
| T12 Settlement Execute | API RBAC + RPC | RLS on settlement_requests | Yes | APPROVED prerequisite |

**Critical Finding:** Contract completion (T9) has **no authorization boundary** because no operation exists. Any implementation must add authorization for who can complete a contract (likely system listener on DeliveryConfirmed event).

### 9.3 Race Conditions and Duplicate Requests

| Transition | Idempotency | Duplicate Handling |
|---|---|---|
| T1 Handoff | Yes — second call aborts at triad guard (match no longer PROPOSED) | No duplicate booking |
| T3/T4 Contract Sign | Yes — `signature_already_recorded` / `contract_already_finalized` | No side effects on retry |
| T5 Tracking Update | Partial — version field referenced but not enforced | No explicit duplicate prevention |
| T6 POD Submit | No — no idempotency key | Duplicate PODs possible |
| T7 POD Verify | No — POD already verified returns 409 conflict | Rejection prevented |
| T12 Settlement Execute | Partial — RPC handles idempotency | Duplicate execution prevented by SECDEF |

### 9.4 Financial Model Consistency

| Principle | Status | Evidence |
|---|---|---|
| No Custody (ESS-001F §2.1) | COMPLIANT | Escrow held by regulated banking partners; no NexCargo balance storage |
| Auditable flows (ESS-001F §2) | COMPLIANT | Double-entry ledger entries; escrow state tracking |
| Bank-validated transactions (ESS-001F §2) | COMPLIANT | `execute_settlement` RPC authoritative amounts |
| AI cannot execute financial actions | COMPLIANT | No AI financial decision paths; human/API only |
| Settlement amount derivation | COMPLIANT | Amounts from escrow_records, not client input |

### 9.5 Tenant and Participant Isolation

- RLS policies enforce participant isolation at database level
- `contracts_shipper_read` / `contracts_transporter_read` policies admit only booking parties
- `proof_of_delivery` INSERT policy enforces dual-parent + transporter-party boundary
- `shipment_tracking_records` RLS restricts to record owner's booking
- Cross-party access returns 403 (verified: 18/18 document read legs)

### 9.6 Data Disclosure

- Contract acceptance route returns uniform CONTRACT_NOT_FOUND for non-parties (F-I5-03 remediation, migration 065)
- No lifecycle state disclosed to unauthorized callers
- Document read path: anon 401, Shipper 200, Transporter 200, cross-party 403

---
*End of Part 2. Continues in Part 3 (Dependency Register, Gap Register, Remediation Proposal, LA Decision Register).*
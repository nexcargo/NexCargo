# NEXCARGO — I-6 DECISION PREPARATION REPORT (Part 3 of 4)

Continuing from Part 2 (Capabilities 4-6, Lifecycle Diagram, Transition Matrix, Cross-Capability Security Analysis).

---

## 10. INHERITED DEPENDENCY REGISTER

### 10.1 G-1 — Matches Privilege Gap (D-WS02-2)

| Field | Detail |
|---|---|
| **Finding ID** | G-1 / D-WS02-2 |
| **Origin** | Pre-I-6 WS-02 remediation; escalated as D-WS02-2 |
| **Affected Operation** | `public.marketplace_book_handoff` (matches PROPOSED→ACCEPTED) |
| **Precise Defect** | `GRANT UPDATE ON marketplace_schema.matches TO authenticated` + ownership-bound UPDATE policy missing. The handoff function (SECURITY INVOKER) performs `UPDATE marketplace_schema.matches SET status='ACCEPTED' WHERE id=p_match_id AND status='PROPOSED'`; without the grant+policy the authenticated session cannot complete this UPDATE. |
| **Correction Applied (067)** | Migration 067 fixed the `booking_id` NOT NULL abort (gen_random_uuid added). **This migration is applied.** |
| **Residual Gap** | After 067, handoff fails at the matches UPDATE due to missing privilege. Live-confirmed null booking_id / 500 error before 067; post-067 the matches privilege is the remaining blocker. |
| **I-6 Transitions Dependent** | T1 (Match PROPOSED→ACCEPTED). This is the **entry point** to the entire booking lifecycle. |
| **Can I-6 Progress via Another Path?** | **NO.** No alternative path creates a booking from a match. `confirm_booking_with_contract` requires an existing booking in ALIGNMENT_CHECKED; without handoff no booking exists. |
| **Blocks Entire Exit Criterion?** | **YES** — the first transition of the lifecycle cannot complete for marketplace-sourced bookings. |
| **Independent I-6 Capabilities?** | Capabilities 2-4 (tracking/POD/delivery) have runtime code and tests but cannot be exercised end-to-end without a booking. Capability 5 (contract completion) is independently defective. Capability 6 (settlement) requires an escrow record tied to a booking. |
| **Security Implications of Grant** | Grant must be **column-scoped** (status, updated_at, version only) and **ownership-bound** via RLS policy (Shipper owns published listing). Unrestricted UPDATE would let any authenticated user alter any match (score, ranking, reason_trace). |
| **Minimum Safe Remediation** | `GRANT UPDATE (status, updated_at, version) ON marketplace_schema.matches TO authenticated;` + `CREATE POLICY matches_shipper_update FOR UPDATE TO authenticated USING (shipper_id = auth.uid()) WITH CHECK (shipper_id = auth.uid())`. |

**Evidence:** `marketplace_book_handoff` function (migration 067 lines 236-242: `UPDATE marketplace_schema.matches SET status='ACCEPTED'`); migration 027 grants SELECT only; migration 069 grants column-level UPDATE (status, updated_at, version) — verify whether 069 is applied live.

**Live Verification Attempt (2026-11-23):**
| Query | Result |
|---|---|
| `supabase-postgres.query` — migrations table | **FAILED** — `getaddrinfo ENOTFOUND db.cvdggspiudmudbbdkjrc.supabase.co` |
| `supabase-mcp.list_mcp_resources` | **NULL** — no resources exposed |

**Residual Uncertainty:** Cannot confirm live database state of migration 069. The matches privilege gap (G-1) may be:
- (A) **Partially resolved** if 069 applied (column-scoped UPDATE grant exists) but ownership-bound policy still missing
- (B) **Fully unresolved** if 069 not applied (original G-1 state persists)

**Minimum safe remediation for G-1 (pending live verification):**

| Item | Origin | Current Status | Specification Dependency | Lifecycle Impact | New LA Decision Needed |
|---|---|---|---|---|---|
| **A. Booking accept/decline** | WS-05 deferred to LA | No booking accept/decline API exists; booking status machine requires ALIGNMENT_CHECKED→CONFIRMED, no DECLINED status | MOD-002 §5.1 (state machine) — no explicit decline transition specified | Prevents consumer-facing booking rejection; shipper can only confirm | **DEC-I6-04** |
| **B. Proof of pickup** | WS-05 deferred to LA | No proof-of-pickup implementation | MOD-003 §4.6 (POD is proof of DELIVERY, not pickup) | Pickup not verified; operational gap | **DEC-I6-04** |
| **C. Transporter POD verification** | WS-05 deferred to LA; A/B/C | MODERATOR+ only; Transporter role not in verify authorization | MOD-003 §4.6/§7.5 — verification authority not explicitly assigned to Transporter | Transporter cannot self-verify own POD; depends on governance role | **DEC-I6-03** |

**Assessment:** None of A/B/C is a **mandatory specification compliance** issue for the I-6 core exit criterion. The MOD-003 spec defines POD verification (any verifier role) but does not mandate Transporter verification. Current MODERATOR+ model is **specification-compliant**. A/B/C are **genuine product design choices** — escalate to LA, do not independently approve or reverse deferrals.

---

### 10.3 E — External Provider Accounts

| Field | Detail |
|---|---|
| **Finding ID** | E |
| **Origin** | WS-05 external provider escalation |
| **Affected Functionality** | Email (SendGrid/AWS SES), SMS (Twilio), Push (FCM), WhatsApp Business API |
| **Current Status** | No credentials in repo; stubs return `FAILED PROVIDER_NOT_CONFIGURED` |
| **I-6 Blocking?** | **NO** — external dependency, not I-6 core logic. I-6 capabilities function with mocks/stubs. |
| **Distinction** | Internal implementation completeness: PRESENT (stubs exist). Provider integration completeness: STUB ONLY. Configuration/credential readiness: ABSENT. Production operational readiness: NOT READY (no live providers). |
| **Recommendation** | **ESCALATE** — no credentials to invent; use mocks until sandbox keys available. Do not claim external integration verified. |

---

### 10.4 WS-04 — Cleanup (LA Retained)

| Field | Detail |
|---|---|
| **Origin** | Pre-I-6 WS-04 |
| **Disposition** | LA retained decision; no action taken |
| **Instruction** | Preserve previous LA disposition. Do not reopen cleanup or perform destructive changes without new evidence and explicit authorization. |

---

## 11. CONFIRMED GAP REGISTER

| Gap ID | Capability | Requirement (Source) | Current Behavior | Expected Behavior | Root Cause | Impact | Classification |
|---|---|---|---|---|---|---|---|
| **G-1** | Capability 1 (entry) | Booking handoff from match; triad coherence (MOD-001, MOD-002 §5) | Handoff blocked; matches UPDATE not authorized | PROPOSED→ACCEPTED completes; booking created | Missing grant + ownership-bound policy | **BLOCKED** — lifecycle entry | BLOCKED BY INHERITED DEPENDENCY |
| **G-2** | Capability 5 | Contract cannot reach COMPLETED until DeliveryConfirmed; listener required (MOD-002 §4.2, §5.2, §679) | No contract COMPLETED status persisted; no event listener | Contract COMPLETED distinct persisted state; DeliveryConfirmed → contract COMPLETED | No contract completion operation/listener implemented | **DEFECTIVE** — contractual state never reached | IMPLEMENTED — DEFECTIVE |
| **G-3** | Capability 3 | POD verification (MOD-003 §4.6/§7.5) | MODERATOR+ verify only; Transporter verify absent | POD verification authority defined per product decision | Deferred A/B/C; spec does not mandate Transporter verify | Transporter cannot self-verify | DEFERRED — LA DECISION REQUIRED |
| **G-4** | Capabilities 1, 3 | Booking accept/decline, proof-of-pickup (MOD-002 §5.1) | No decline path; no pickup proof | Defined product flows | Deferred to LA | Consumer-facing actions incomplete | DEFERRED — LA DECISION REQUIRED |
| **G-5** | Capability 6 | Settlement state machine; atomic execution (MOD-013 §4.3/§5.5) | Duplicate validation block; missing error-context pinning | Clean single validation; robust error mapping | Redundant code; no error pinning | Cosmetic; no financial impact | IMPLEMENTED — DEFECTIVE |
| **G-6** | Cross-capability | Settlement ordered after contract completion (MOD-002 §8) | Settlement can execute without contract COMPLETED | Settlement ordered after contract completion | No contract completion → no ordering anchor | Settlement may execute prematurely | IMPLEMENTED — DEFECTIVE (dependency on G-2) |
| **G-7** | Capability 3 | Offline POD capture (MOD-003 §4.6) | Online only | Offline capture + deferred upload | Not implemented | Offline delivery scenarios fail | PARTIALLY IMPLEMENTED |

---

## 12. MINIMUM REMEDIATION PROPOSAL

> **Read-only exercise. These are PROPOSALS ONLY. No migration, code patch, or implementation is authorized.**

### G-1: Matches Privilege Gap

| Field | Detail |
|---|---|
| **Finding ID** | G-1 |
| **Capability** | Capability 1 (entry to lifecycle) |
| **Requirement** | Booking handoff PROPOSED→ACCEPTED must complete under authenticated Shipper session (MOD-001 match lifecycle; MOD-002 §5.1) |
| **Current Behavior** | Handoff UPDATE on matches fails; no grant/policy for authenticated UPDATE |
| **Expected Behavior** | Authorized Shipper can move own match PROPOSED→ACCEPTED; triad coherence preserved |
| **Root Cause** | Missing column-scoped GRANT + ownership-bound RLS policy (residual of D-WS02-2) |
| **Impact** | Functional — blocks entire lifecycle entry |
| **Proposed Correction** | Column-scoped GRANT UPDATE (status, updated_at, version) + ownership-bound RLS UPDATE policy; verify whether migration 069 already provides this before any new grant |
| **Files/Objects** | `marketplace_schema.matches`; migration 069 (verify live application) |
| **Dependencies** | Confirm 069 applied; LA approval for any new grant |
| **Verification** | Live handoff accept via authenticated session; direct-RPC probe; triad coherence test |
| **Risk** | Over-broad grant = security exposure; column scope + policy mitigate |
| **LA Decision** | **DEC-I6-01** |

### G-2: Contract Completion

| Field | Detail |
|---|---|
| **Finding ID** | G-2 |
| **Capability** | Capability 5 |
| **Requirement** | Contract reaches COMPLETED only via MOD-003 DeliveryConfirmed event (MOD-002 §4.2, §5.2, §679) |
| **Current Behavior** | Contract stays ACTIVE; only tracking reaches COMPLETED; `completedAt` never set |
| **Expected Behavior** | On DeliveryConfirmed: contract status→COMPLETED, `completedAt`=timestamp, distinct persisted state |
| **Root Cause** | No event listener bridge MOD-003→MOD-002; no completion operation |
| **Impact** | Data integrity — cannot distinguish completed contracts; affects dashboards/reports/settlement ordering |
| **Proposed Correction** | Implement DeliveryConfirmed consumer that transitions contract ACTIVE→COMPLETED (with `validateContractTransition` update to allow ACTIVE→COMPLETED); persist `completedAt`; idempotent |
| **Files/Objects** | `contract-state-machine.ts` (VALID_TRANSITIONS), new listener consuming `DeliveryConfirmedSignal` (`bc-contract.ts`), `logistics_schema.contracts` |
| **Dependencies** | MOD-003 DeliveryConfirmed event emission (design-time only currently) |
| **Verification** | Contract completion transition test; DeliveryConfirmed event bridge test; settlement-after-completion ordering test |
| **Risk** | Event emission currently non-blocking (PROMPT 0 v1.1 §1039 deferred); completion reliability depends on event bus |
| **LA Decision** | **DEC-I6-02** |

### G-3: Transporter POD Verification

| Field | Detail |
|---|---|
| **Finding ID** | G-3 |
| **Capability** | Capability 3 |
| **Requirement** | POD verification authority (MOD-003 §4.6/§7.5) |
| **Current Behavior** | MODERATOR+ only verify |
| **Expected Behavior** | Per product decision — MODERATOR+ (compliant) OR include Transporter |
| **Root Cause** | Deferred product decision; spec does not mandate Transporter verify |
| **Impact** | Operational — Transporter cannot self-verify |
| **Proposed Correction** | LA decision only; if approving Transporter verify, add role to `assertApiAuthorization` matrix for `pod` update with ownership binding |
| **Files/Objects** | `verify/route.ts` line 30 |
| **Dependencies** | DEC-I6-03 |
| **Verification** | POD verify authorization matrix test |
| **Risk** | Self-verification conflict of interest (Transporter verifies own POD) — governance tradeoff |
| **LA Decision** | **DEC-I6-03** |

### G-4: A/B/C Product Decisions

| Field | Detail |
|---|---|
| **Finding ID** | G-4 |
| **Capability** | Capabilities 1, 3 |
| **Requirement** | Booking accept/decline, proof-of-pickup (MOD-002 §5.1) |
| **Current Behavior** | No decline; no pickup proof |
| **Expected Behavior** | Per product decision |
| **Root Cause** | Deferred to LA |
| **Impact** | Consumer-facing actions incomplete |
| **Proposed Correction** | LA decision; no I-6 core blocker |
| **Files/Objects** | Booking state machine; POD service |
| **Dependencies** | DEC-I6-04 |
| **Verification** | Booking decline flow test; pickup proof flow test |
| **Risk** | Scope creep beyond I-6 core |
| **LA Decision** | **DEC-I6-04** |

### G-5: Settlement Service Defects

| Field | Detail |
|---|---|
| **Finding ID** | G-5 |
| **Capability** | Capability 6 |
| **Requirement** | Settlement state machine; atomic execution (MOD-013 §4.3/§5.5) |
| **Current Behavior** | Duplicate validation block (lines 68-128); no error-context pinning on RPC |
| **Expected Behavior** | Single validation; robust error mapping |
| **Root Cause** | Redundant code; missing error pinning |
| **Impact** | Cosmetic; no financial correctness impact |
| **Proposed Correction** | Remove duplicate block (keep one set); add error-context to `execute_settlement` RPC call |
| **Files/Objects** | `settlement-execution-service.ts` lines 68-128, 131-186 |
| **Dependencies** | None |
| **Verification** | Settlement flow test; execute error-mapping test |
| **Risk** | Minimal — code quality only |
| **LA Decision** | **DEC-I6-06** (low priority) |

### G-6: Settlement Ordering

| Field | Detail |
|---|---|
| **Finding ID** | G-6 |
| **Capability** | Capability 6 (dependency on G-2) |
| **Requirement** | Settlement after contract completion (MOD-002 §8) |
| **Current Behavior** | Settlement can execute without contract COMPLETED |
| **Expected Behavior** | Settlement ordered after contract completion |
| **Root Cause** | No contract completion anchor (G-2) |
| **Impact** | Settlement may execute prematurely |
| **Proposed Correction** | Add precondition: settlement execution requires contract COMPLETED (after G-2) |
| **Files/Objects** | `settlement-execution-service.ts`; settlement preconditions |
| **Dependencies** | G-2 (contract completion) |
| **Verification** | Settlement-before-completion rejection test |
| **Risk** | Order-of-operations dependency |
| **LA Decision** | Resolved by G-2 |

### G-7: Offline POD Capture

| Field | Detail |
|---|---|
| **Finding ID** | G-7 |
| **Capability** | Capability 3 |
| **Requirement** | Offline POD capture + deferred upload (MOD-003 §4.6) |
| **Current Behavior** | Online only |
| **Expected Behavior** | Offline capture + sync |
| **Root Cause** | Not implemented |
| **Impact** | Offline delivery scenarios fail |
| **Proposed Correction** | Defer; mobile sync route exists (`/api/mobile/sync`) but POD offline capture not wired |
| **Files/Objects** | POD service; mobile sync |
| **Dependencies** | MOD-008 mobile applications |
| **Verification** | Offline POD sync test |
| **Risk** | Larger scope; MOD-008 dependency |
| **LA Decision** | DEFERRED |

---

## 13. LA DECISION REGISTER

### DEC-I6-01: Matches Privilege Gap (G-1)

| Field | Detail |
|---|---|
| **Question** | Should the column-scoped `GRANT UPDATE (status, updated_at, version) ON marketplace_schema.matches TO authenticated` + ownership-bound RLS UPDATE policy be applied to unblock the handoff accept flow? |
| **Relevant Requirement** | MOD-001 match lifecycle; MOD-002 §5.1 booking creation from match |
| **Current Implementation** | SELECT granted (027); column UPDATE grant appears in 069 (verify live application); residual live failure pre-067 |
| **Options** | (A) Apply grant+policy now; (B) verify 069 first; (C) defer |
| **Technical Consequences** | (A) unblocks lifecycle; (B) avoids duplicate grant; (C) blocks I-6 entry |
| **Security Implications** | Column-scoped + ownership-bound = safe; unrestricted = exposure |
| **Operational/Business** | (A/B) enables end-to-end; (C) stalls |
| **Dependencies** | Confirm 069 live state |
| **Agent Recommendation** | **APPROVE (A), but first VERIFY 069 live state** — if 069 already provides the grant+policy, no new grant needed; if not, apply column-scoped grant |
| **Consequence of Deferring** | I-6 exit criterion cannot be met |

### DEC-I6-02: Contract Completion (G-2)

| Field | Detail |
|---|---|
| **Question** | Should a distinct contract completion operation (DeliveryConfirmed listener + ACTIVE→COMPLETED transition + completedAt persistence) be implemented? |
| **Relevant Requirement** | MOD-002 §4.2, §5.2, §679 |
| **Current Implementation** | No contract COMPLETED persisted; no listener |
| **Options** | (A) Implement listener + transition; (B) document tracking COMPLETED as contract completion (NON-COMPLIANT); (C) defer |
| **Technical Consequences** | (A) compliant distinct state; (B) violates MOD-002; (C) defect persists |
| **Security Implications** | Completion authorization (system listener) needed |
| **Operational/Business** | (A) enables accurate reporting/settlement ordering |
| **Dependencies** | MOD-003 DeliveryConfirmed event emission |
| **Agent Recommendation** | **APPROVE (A)** — required by MOD-002; currently defective |
| **Consequence of Deferring** | Contract COMPLETED never persists; settlement ordering (G-6) unresolved |

### DEC-I6-03: Transporter POD Verification (G-3)

| Field | Detail |
|---|---|
| **Question** | Should Transporter role be authorized to verify PODs, or remain MODERATOR+ only? |
| **Relevant Requirement** | MOD-003 §4.6/§7.5 |
| **Current Implementation** | MODERATOR+ only |
| **Options** | (A) Keep MODERATOR+ (spec-compliant); (B) add Transporter with ownership binding; (C) defer to next sprint |
| **Technical Consequences** | (A) compliant; (B) self-verification risk; (C) no change |
| **Security Implications** | (B) Transporter verifies own POD = conflict of interest |
| **Operational/Business** | (B) faster but weaker governance |
| **Dependencies** | None |
| **Agent Recommendation** | **DEFER (C)** — spec does not mandate; current model compliant; product decision |
| **Consequence of Deferring** | Transporter cannot self-verify; relies on governance role |

### DEC-I6-04: A/B/C Product Decisions (G-4)

| Field | Detail |
|---|---|
| **Question** | Should booking accept/decline API, proof-of-pickup, and Transporter POD verification be defined and implemented? |
| **Relevant Requirement** | MOD-002 §5.1 (state machine); MOD-003 §4.6 |
| **Current Implementation** | No decline; no pickup proof |
| **Options** | (A) Define and implement; (B) defer to next sprint; (C) drop |
| **Technical Consequences** | (A) completes consumer flow; (B) preserves scope; (C) scope reduction (requires roadmap change) |
| **Security Implications** | Decline path needs authorization |
| **Operational/Business** | (A) consumer-facing completeness |
| **Dependencies** | DEC-I6-03 |
| **Agent Recommendation** | **DEFER (B)** — not I-6 core blocker; product decision |
| **Consequence of Deferring** | Consumer actions incomplete |

### DEC-I6-05: E External Provider Accounts

| Field | Detail |
|---|---|
| **Question** | Provide credentials/config for external providers, or confirm mock-only operation? |
| **Relevant Requirement** | ESS-001A–E |
| **Current Implementation** | Stubs return FAILED PROVIDER_NOT_CONFIGURED |
| **Options** | (A) Provide credentials; (B) confirm mock-only; (C) escalate |
| **Technical Consequences** | (A) enables live notifications; (B) I-6 core unaffected; (C) blocked |
| **Security Implications** | Credentials handling |
| **Operational/Business** | (A) production ready |
| **Dependencies** | Provider onboarding |
| **Agent Recommendation** | **ESCALATE (C)** — no credentials in repo; cannot invent |
| **Consequence of Deferring** | External integrations remain stubbed; I-6 core unaffected |

### DEC-I6-06: Settlement Service Defects (G-5)

| Field | Detail |
|---|---|
| **Question** | Should duplicate validation block be removed and error-context pinning added? |
| **Relevant Requirement** | MOD-013 §5.5 |
| **Current Implementation** | Duplicate block; no error pinning |
| **Options** | (A) Clean up; (B) leave as-is (cosmetic) |
| **Technical Consequences** | (A) code quality; (B) redundancy persists |
| **Security Implications** | None |
| **Operational/Business** | None |
| **Dependencies** | None |
| **Agent Recommendation** | **APPROVE (A)** — low-risk cleanup |
| **Consequence of Deferring** | Cosmetic defect persists |

### Decision Summary

| Decision | Mandatory Spec Compliance? | Agent Recommendation | Blocks I-6? |
|---|---|---|---|
| DEC-I6-01 (G-1) | Yes (handoff) | **Verify 069 live state first; then APPROVE if needed** | **YES — blocks entry** |
| DEC-I6-02 (G-2) | Yes (MOD-002) | **APPROVE** | **YES — blocks exit** |
| DEC-I6-03 (G-3) | No (design choice) | DEFER | No |
| DEC-I6-04 (G-4) | No (design choice) | DEFER | No |
| DEC-I6-05 (E) | No (external) | ESCALATE | No |
| DEC-I6-06 (G-5) | No (cosmetic) | APPROVE (low priority) | No |

**Live Database Verification Attempt (2026-11-23):**
- `supabase-postgres.query` failed with `getaddrinfo ENOTFOUND db.cvdggspiudmudbbdkjrc.supabase.co`
- `supabase-mcp.list_mcp_resources` returned null
- **Implication:** Cannot confirm live state of migration 069; must verify before DEC-I6-01

---
*End of Part 3. Continues in Part 4 (Verification & Acceptance Plan, Readiness Assessment, Roadmap Impact, Risks, Final Recommendation, Evidence Appendix).*
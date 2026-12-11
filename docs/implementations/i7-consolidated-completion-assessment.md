# NEXCARGO — I-7 Financial Workflow: Consolidated Completion Assessment

**Assessment type:** Read-only consolidated audit
**Repository:** `G:\NexCargo\nexcargov2`
**Branch / HEAD:** `main` / `37a755f313648ed28bd72b75e9de85b594c10dd6`
**Dev database:** Supabase `cvdggspiudmudbbdkjrc`
**Assessed:** 2026-12-03
**Deliverable scope:** This document only. No other file was created or modified; no database write, migration, provider call, credential change, commit, push, deploy, reset or branch switch was performed.

**Evidence rule used throughout:** repository contents, live dev-database introspection, and previously recorded test results are reported as three separate classes of evidence. Prior reports' test claims are recorded as *reported*, not as re-executed by this audit. Migration filenames are never treated as proof of implementation; sandbox behaviour is never treated as production readiness; `SECURITY DEFINER` alone is never treated as security.

---

## 0. Scope Basis (authoritative anchors)

I-7 is the Financial Workflow / Productization financial workstream. Its implemented increments are evidenced by migrations 082–093 and their governing specs:

| Increment | Governing requirement anchors | Principal artifacts |
|---|---|---|
| I-7.1 Payment DB restoration | MOD-005 §4.2 (Payment Intent); ESS-001F §4 (Payment Channels); 082 header | 082, payment routes, `PaymentInitiationService` |
| I-7.2 / I-7.2.1 Provider foundation | ESS-001D §4 (Webhook Verification); ESS-001F §2.2; 085 header | 085, `provider_webhook_event_store.ts`, `/api/webhooks/payment` |
| I-7.3.1 Dispute authority | MOD-005 §4.4, §5.1; MOD-015 §4.2/§7.3; PROMPT 0 v1.3 §PERMISSION RULES | 086, dispute hold/resolution routes |
| I-7.3.2 Escrow transition authority | MOD-005 §7.2–§7.4; MOD-013 §7.1–§7.3 | 087, `advance_escrow_state` |
| I-7-FIN-01 Release finality | ESS-001F §6, §7; MOD-013 §5.5; PROMPT 0 v1.3 (provider sole execution authority) | 088, `/api/settlements`, `/api/webhooks/settlement` |
| I-7.4.1 Refund authority | MOD-005 §4.4; MOD-013 §4.6; PROMPT 0 v1.3 §PERMISSION RULES | 089, 090, `/api/refunds*` |
| I-7.4.2 Refund execution & confirmation | Same as I-7.4.1 plus ESS-001D §13 | 091, 092, 093, `/api/refunds/[id]/prepare`, `/api/webhooks/refunds` |

**Settled LA decisions preserved (not reinterpreted):**
- I-7.4.1 is accepted complete.
- I-7.4.2 lifecycle is implemented and verified against dev; refund accounting and provider activation are deferred.
- Prepare leaves refund `AUTHORIZED` and instruction `PREPARED`; only `submit_refund_execution` (service_role) may set `AWAITING_EXTERNAL_CONFIRMATION`; only `confirm_refund_via_webhook` (service_role) may set `CONFIRMED`; confirmation writes no ledger entry.
- MODERATOR is excluded from every refund action, including financial reads.
- Refunds use `financial_schema.refund_outbound_instructions`, never `provider_webhook_events`.
- Migrations 091–093 are applied to dev only; provider adapters remain inactive.

---

## 1. Executive Assessment

**Verdict: I-7 is NOT complete as an end-to-end financial workflow.** The internal authority model (who may authorize, instruct, confirm) is largely implemented and database-enforced, and the protected I-6/I-7 invariants are intact. The workflow is not acceptance-ready because three independent classes of gap remain:

1. **Reproducibility / evidence integrity (INCOMPLETE).** The on-disk migration 091 cannot execute as written, and the on-disk 091/092 semantics do not match what is live in dev. A clean rebuild from the repository would fail or reproduce different behaviour. Dev data was produced by an older/legacy path and does not conform to the current finality rules.
2. **Functional completeness (INCOMPLETE).** Reconciliation is keyed to ledger references the current authoritative functions no longer write, so it will report false mismatches on current data. Refund confirmation deliberately performs no accounting, and provider-failure recovery paths can strand a refund or settlement in a non-retryable state.
3. **External dependencies (BLOCKED).** No production provider contract, endpoint, credential or submission worker exists. Adapters are sandbox/placeholder only. Real refund/settlement execution cannot occur.

**What is genuinely solid:**
- Provider is the sole external execution authority in the implemented paths; confirmation RPCs are `service_role`-only.
- All eight protected I-6/I-7 function definitions and ACLs match the hashes pinned by migration 088 exactly.
- MODERATOR exclusion is enforced in both the RBAC map and the database for financial actions and reads.
- Refund outbound/event tables expose no direct table privileges to client or service roles; all access is via `SECURITY DEFINER` RPCs with pinned `search_path`.
- Settlement/refund confirmation require the issued instruction, bind the provider reference, and validate amount, currency and recipient.

**Dev vs production distinction:** Development has a credible *internal* lifecycle (reported 14/14 refund lifecycle and 35/35 focused tests in rolled-back transactions, not re-run here). Its data state is not acceptance evidence. Production is blocked on provider contracts, accounting sign-off, operational reconciliation, and secrets/observability.

---

## 2. Functional Traceability Matrix

Classification legend: **COMPLETE — VERIFIED** (implementation exists and the specific property was verified against live dev state or pinned hashes during this audit); **IMPLEMENTED — PARTIALLY VERIFIED** (code + live schema exist; end-to-end behaviour not re-executed here); **INCOMPLETE**; **BLOCKED — EXTERNAL DEPENDENCY**; **PENDING — LA DECISION**; **NOT REQUIRED**.

| # | Function | Requirement anchor | Repo evidence | Live dev evidence | Classification | Gaps / notes |
|---|---|---|---|---|---|---|
| F1 | Payment intent creation | MOD-005 §4.2; 082 | `POST /api/payments/initiate`, `PaymentInitiationService`, `initiate_payment_intent` | Function present, ACL `authenticated`, def hash matches 088 pin | IMPLEMENTED — PARTIALLY VERIFIED | Route derives amount from escrow; service layer invokes provider adapter (sandbox only). |
| F2 | Payment failure/confirmation webhook | ESS-001D §4; MOD-013 §7.3 | `/api/webhooks/payment` HMAC + durable store + `confirm_payment_via_webhook` | Function present, service_role-only, def/ACL hashes match 088 pin | IMPLEMENTED — PARTIALLY VERIFIED | HMAC fails closed when secret absent. No live e2e re-run in this audit. |
| F3 | Durable inbound provider event store | 085; ESS-001D | `provider-webhook-event-store.ts`; 085 RPCs | `provider_webhook_events` exists, RLS on, zero direct grants; 3 SECDEF RPCs | COMPLETE — VERIFIED | Claim/complete pattern; 16 KiB cap; unique `(provider, provider_event_id)`. |
| F4 | Provider adapters / real execution | ESS-001F §4; 085 | sandbox adapter; production adapters throw; registry returns sandbox | No production credentials/endpoints reachable | BLOCKED — EXTERNAL DEPENDENCY | M-Pesa portal unavailable; e-Mola/mKesh contracts unverified; bank/card unknown. |
| F5 | Settlement request / approval / instruction | MOD-013 §4.3, §5.5; 088 | `/api/settlements`, `SettlementExecutionService`, `create_settlement_request`, `approve_settlement`, `execute_settlement` | Functions present; ACLs as designed; `approve_settlement` hash matches 088 | IMPLEMENTED — PARTIALLY VERIFIED | Instruction writes PENDING ledger, `funds_moved=false`, contract must be COMPLETED. |
| F6 | Settlement external confirmation / finality | ESS-001F §6, §7; 088 | `/api/webhooks/settlement` → `confirm_settlement_via_webhook` | service_role-only; binds instruction ref, validates amount/currency/recipient, aligns ledger | IMPLEMENTED — PARTIALLY VERIFIED | Dev's one EXECUTED settlement predates this path (legacy refs) and is not proof. |
| F7 | Escrow state authority | MOD-005 §7.2–§7.4; 087 | `advance_escrow_state`; escrow service state map | Function present, ACL `postgres`-only | IMPLEMENTED — PARTIALLY VERIFIED | Participants may advance release states once an EXECUTED settlement exists (see R6). |
| F8 | Dispute hold / financial outcome | MOD-005 §4.4, §5.1; 086 | `/api/disputes/[id]/hold`, `/resolution`; `raise_dispute_hold`, `resolve_dispute_financial_outcome` | Both present; resolution records obligation only, `funds_moved=false` | IMPLEMENTED — PARTIALLY VERIFIED | Must be followed by a separate settlement instruction + provider confirmation. |
| F9 | Refund request / authorize / reject | I-7.4.1; 089/090 | `/api/refunds`, `.../authorize`, `.../reject`; 3 SECDEF RPCs | `refund_instructions` exists; SELECT-only grant; RBAC excludes MODERATOR | IMPLEMENTED — PARTIALLY VERIFIED | No funds moved. Rejection requires reason; idempotency on caller+key. |
| F10 | Refund prepare / submit / confirm | I-7.4.2; 091–093 | `.../prepare`, `RefundExecutionService`, `/api/webhooks/refunds` | Tables + `prepare/submit/confirm` present; ACLs correct; 093 body live | IMPLEMENTED — PARTIALLY VERIFIED | Submit has no route by design (service_role worker). **No worker exists.** Repo/live drift (R2). |
| F11 | Refund accounting / ledger | MOD-013 §4.4, §7; 092/093 comments | Confirmation RPC explicitly writes no ledger | `refund_instructions` has no ledger linkage | PENDING — LA DECISION | Fee reversal, clearing account, partial-refund balance, chargeback representation undecided. |
| F12 | Reconciliation (on-demand) | MOD-013 §6.3; MOD-005 §7.6 | `/api/reconciliation/[escrowId]`, `reconciliation-service.ts` | Route uses service-role reads; no dedicated RPC | INCOMPLETE | Keyed to `pay-<id>` / `settle-<id>`; current functions write `TXN-PAY-<id>` / `TXN-STL-INSTR-<id>` → false mismatches. Route also omits settlement checks (R1). |
| F13 | Ledger double-entry / immutability | MOD-013 §4.4; ESS-001F §7 | SQL RPCs insert balanced pairs; TS ledger utility | `financial_ledger_entries` SELECT-only for authenticated; no direct write grants | IMPLEMENTED — PARTIALLY VERIFIED | Arithmetic balance enforced post-state; economic account semantics are mirror-pairs, not a chart of accounts (R8). No immutability trigger, but privilege model blocks direct writes. |
| F14 | RBAC + MODERATOR exclusion | PROMPT 0 v1.3 §PERMISSION RULES | `integration-wiring.ts` action map; route guards | RPC-level role checks; refund RLS excludes MODERATOR | COMPLETE — VERIFIED | `refund_submit` map entry is unusable by design (no route + service_role-only RPC) — cosmetic inconsistency (R9). |
| F15 | Financial audit trail | ESS-001F §13; MOD-010 §4.5 | `audit_financial_change()` triggers | Triggers on escrow, intents, settlements, fee config, refunds, outbound, ledger | IMPLEMENTED — PARTIALLY VERIFIED | Writes to `compliance_schema.audit_logs`; trigger presence verified, content retention not re-tested. |
| F16 | Platform fee configuration | MOD-013; 082 | `update_platform_fee_config` | Present; def/ACL hash matches 088 | IMPLEMENTED — PARTIALLY VERIFIED | Current dev fee = 5.00; fee reversal on refund is undecided. |
| F17 | Refund webhook ingress | ESS-001D §13; 092/093 | `/api/webhooks/refunds` HMAC + durable + `confirm_refund_via_webhook` | Confirm RPC service_role-only, live 093 idempotency | IMPLEMENTED — PARTIALLY VERIFIED | Provider reference/amount/currency/recipient validated. |
| F18 | Automated tests | Project AGENTS.md §7 | Vitest suites for all financial areas | Static migration guards dominate; some unit tests | IMPLEMENTED — PARTIALLY VERIFIED | I-7.4.2/I-7-FIN-01 suites read disk and assert strings; live DB behaviour verified separately, not in CI. |
| F19 | Migration reproducibility | 091/092/093 | On-disk files | Live 091 differs from disk; 092 idempotency unreachable; 093 fixes live only | INCOMPLETE | See R2. A clean rebuild will not reproduce dev. |
| F20 | Scheduled/batch reconciliation | ESS-001F §8.2 | None | None | NOT REQUIRED (deferred) | Code header records deferral. Confirm with LA before relying on this classification. |
| F21 | External-ledger synchronisation | ESS-001F §2.4, §7.1 | None | None | INCOMPLETE | No external ledger mirror or sync worker. Production-relevant. |
| F22 | Escrow Intervention Request (EIR) | ESS-001F §15.6–§15.10 | None found | None | NOT REQUIRED for I-7? | Governed object defined by spec but not in this workflow's implemented scope. Flag for LA if I-7 is expected to cover it. |

---

## 3. Financial Architecture Integrity

### 3.1 Authority boundaries — sound
- **Payment confirmation** is `service_role`-only and is the only writer of `CONFIRMED` + `FUNDS_LOCKED`.
- **Settlement execution** (`execute_settlement`) issues an instruction only: `funds_moved=false`, ledger `PENDING`, `AWAITING_AUTHORISED_PROVIDER_CONFIRMATION`.
- **Settlement completion** is `service_role`-only and requires a matching issued instruction, positive amount/currency/recipient checks, and balanced instruction ledger.
- **Refund authorization** and **prepare** are ADMIN/SUPER_ADMIN; **submit/confirm** are `service_role`-only. Confirmation writes no ledger.
- **Dispute resolution** records an obligation and leaves escrow `DISPUTE_HOLD`; it does not release funds.

### 3.2 Protected I-6/I-7 invariants — verified unchanged
Live `md5(pg_get_functiondef(...))` and `md5(proacl::text)` for all eight functions pinned by 088 match exactly:

| Function | Definition MD5 (live = 088 pin) | ACL MD5 (live = 088 pin) |
|---|---|---|
| `approve_settlement` | `762a6360e91aed28e439b78664ae74ea` | `5fc13192159b7c60c3a808895ae2c2c8` |
| `confirm_payment_via_webhook` | `a0c707f6a7dadb96bf675837bf5025fe` | `db23e67d6fad77fdfa003856d807d6af` |
| `initiate_payment_intent` | `a46b817f5b77e6afa99e64ad31a086f5` | `5fc13192159b7c60c3a808895ae2c2c8` |
| `accept_and_finalize_contract` | `c32f0e9dda8457837c9a515a024eaffe` | `d1707186c8e5f1577bde2338d7541aec` |
| `complete_contract` | `587acdd250a4b7cc347fedd91321f736` | `5fc13192159b7c60c3a808895ae2c2c8` |
| `get_escrow_with_details` | `a3612afc7e9858f365a7db3ac51b9c6c` | `5fc13192159b7c60c3a808895ae2c2c8` |
| `update_platform_fee_config` | `b07ddb8422d658227283c8421f86ad1a` | `5fc13192159b7c60c3a808895ae2c2c8` |
| `raise_dispute_hold` | `30ada0881601c8b9cad81be14966386d` | `5fc13192159b7c60c3a808895ae2c2c8` |

This confirms migrations 089–093 did not silently weaken the protected financial functions.

### 3.3 Database posture
- All eight financial tables have RLS enabled.
- `refund_outbound_instructions` and `provider_webhook_events`: **no** direct grants to `anon`, `authenticated`, or `service_role`; access only through SECDEF RPCs.
- `refund_instructions`: `SELECT` only for `authenticated`/`service_role`; writes via RPC.
- Over-grant observations (not exploitable today because RLS has no matching write policy):
  - `escrow_records`: `authenticated` has `UPDATE`, but only a SELECT policy exists.
  - `settlement_requests`: `authenticated`/`service_role` have INSERT/UPDATE grants; only SELECT policies exist for `authenticated`.
  - These are defense-in-depth concerns, not current bypasses.
- All financial write RPCs are `SECURITY DEFINER` with pinned `search_path = pg_catalog, public`.
- Fee/ledger/escrow/settlement/refund tables carry audit triggers writing to `compliance_schema.audit_logs`.

### 3.4 Ledger semantics — arithmetic sound, accounting incomplete
- `confirm_payment_via_webhook` writes a `TXN-PAY-<intent>` pair and asserts a zero net balance.
- `execute_settlement` writes `TXN-STL-INSTR-<settlement>` fee and payout pairs as `PENDING`, and asserts zero net balance at confirmation.
- **Concern:** entries are recorded as transfer-and-mirror pairs (`DEBIT A→B`, `CREDIT B→A`) rather than a conventional chart-of-accounts posting. Net balance is zero, but economic meaning (clearing, receivable, revenue) is not modelled. This is acceptable only if LA accepts the simplified mirror-ledger model.
- No ledger immutability trigger exists; immutability is enforced by the privilege model (no direct write grants) and by SECDEF-only writes. Any future grant change would remove that protection.

### 3.5 Dev data is not acceptance evidence
- Escrow `2e76087e…` is `ESCROW_CLOSED` with `external_transaction_ref = NULL`; current confirmation would set `RELEASED`/`PARTIAL_RELEASE` and a provider reference.
- Settlement `3badf7a7…` is `EXECUTED` with `bank_execution_reference = 'bank-settle-live-tx-001'` and ledger refs `settle-<id>`, not `TXN-STL-INSTR-<id>`.
- A `PENDING` settlement retains `PENDING` ledger entries from 2026-09-09.
- Three payment intents are `CONFIRMED` but ledger refs are `pay-<id>`, not `TXN-PAY-<id>`.
- Conclusion: the dev financial rows were seeded/manually produced under the older C4 path. They cannot validate the current 088–093 pipeline and must not be presented as acceptance evidence.

---

## 4. Critical Risks

| ID | Risk | Severity | Evidence | Consequence |
|---|---|---|---|---|
| R1 | **Reconciliation cannot validate current ledger** | Critical | Route uses `pay-${id}` / `settle-${id}`; RPCs write `TXN-PAY-${id}` / `TXN-STL-INSTR-${id}` (`reconciliation/[escrowId]/route.ts` §88–116; `reconciliation-service.ts` §60–116) | Every current payment/settlement will be reported as unrecorded/mismatched; operator trust in reconciliation collapses. |
| R2 | **Repository/live migration drift** | Critical | On-disk 091 declares `p_provider_submission_reference DEFAULT NULL` before non-default `p_status` (invalid PostgreSQL); live 091 statements use `(id, status, provider_ref, error, correlation)`. On-disk 092 places `refund_already_confirmed` after the `ACCEPTED`/`AWAITING` guards, making it unreachable; live is corrected only by 093 | A clean rebuild fails or produces different behaviour than dev. Incident recovery and environment promotion are unsafe. |
| R3 | **Refund confirmation is not accounting-complete** | Critical | `confirm_refund_via_webhook` returns `funds_moved=true` but writes no ledger; message states accounting deferred | Refunded balances are not reflected in the ledger; reconciliation and financial statements will diverge. |
| R4 | **Provider activation absent** | Blocker | Production adapters throw; registry returns sandbox; no submission worker or route | Refunds stop at `PREPARED`; settlements stop at instruction + `PENDING`; no real money can move. |
| R5 | **Non-retryable failure states** | High | Refund confirmation failure sets instruction `FAILED` but leaves refund `AWAITING_EXTERNAL_CONFIRMATION`; `prepare` requires `AUTHORIZED`; `refund_instructions.FAILED` is unreachable. Settlement failure sets `FAILED`; `execute_settlement` requires `APPROVED` | A provider failure can permanently strand a refund or settlement with no governed recovery path. |
| R6 | **Participants can advance release states** | High | `advance_escrow_state`: non-privileged participant may set `RELEASE_ELIGIBLE`, then `RELEASED`/`PARTIAL_RELEASE` once any `EXECUTED` settlement exists | Weakens "provider is sole execution authority" at the escrow-state layer; a participant can finalize state after confirmation, and the check is not settlement-specific. |
| R7 | **Dev data misrepresents finality** | High | `ESCROW_CLOSED` + null provider ref; legacy ledger refs | False confidence; reconciliation and audits will fail on the seeded dataset. |
| R8 | **Ledger model is not a chart of accounts** | Medium | Mirror debit/credit pairs in SQL; no clearing/receivable/revenue accounts | LA must accept the simplified model or commission a ledger redesign before production. |
| R9 | **RBAC/API surface inconsistencies** | Low | `refund_submit` granted to ADMIN/SUPER_ADMIN in RBAC map but no route exists and RPC is service_role-only; settlement/refund `SETTLEMENT_EXECUTE` semantics | Misleading policy surface; future implementers may expose an unauthorized route. |
| R10 | **Tests are largely static guards** | Medium | `i7-4-2-refund-execution.test.ts`, `i7-fin-01-release-finality.test.ts` read disk and assert substrings | Regressions in live DB behaviour are not caught by CI; the "verified" claim depends on manual rolled-back probes. |
| R11 | **No external ledger sync / scheduled reconciliation** | Medium | No implementation; ESS-001F §2.4, §8.2 | Production cannot detect divergence at scale. |
| R12 | **Parallel mock payment path** | Low | `mod-005/.../payment-orchestration.service.ts` uses hardcoded `MOCK_WEBHOOK_SECRET`; only imported by tests | Dead code today; risk if wired later. |

---

## 5. LA Decisions Required

| ID | Decision needed | Why it blocks completion | Recommended disposition |
|---|---|---|---|
| D1 | Refund accounting: ledger pair(s), fee reversal, clearing account, partial-refund remaining balance, chargeback representation | Refund confirmation currently moves no ledger; F11 cannot complete | Decide the posting model, then implement inside the confirmation RPC or a governed follow-up RPC |
| D2 | Provider activation: which providers, contract status, endpoint/payload ownership, submission-worker host, secrets management | F4/F10 blocked; no real execution | Authorize one provider first (likely M-Pesa) with a signed contract and a sandbox-to-prod acceptance plan |
| D3 | Canonical ledger reference scheme (`TXN-PAY-*`, `TXN-STL-INSTR-*`) and reconciliation source of truth | R1 makes reconciliation unusable | Declare the RPC-written references canonical; repair reconciliation rather than the ledger |
| D4 | Escrow terminal semantics (`RELEASED` vs `ESCROW_CLOSED`) and who may finalize after confirmation | Dev uses `ESCROW_CLOSED`; current RPC sets `RELEASED`; R6 permits participant finalization | Define the single terminal transition and restrict it to the confirmation path or ADMIN/SUPER_ADMIN |
| D5 | Disposition of seeded dev financial data | R7 makes dev a weak acceptance environment | Decide whether to archive/reseed under a recorded, reproducible fixture; do not mutate until decided |
| D6 | How to reconcile on-disk 091/092 with live (forward-only 094 repair vs file correction vs documented divergence) | R2 blocks reproducibility | Prefer a forward-only repair migration plus correcting the on-disk files to match, with hash guards |
| D7 | Whether `refund_submit` remains an RBAC action | R9 | Remove it from the map or add a documented service-only worker contract |
| D8 | Accept or replace the simplified mirror-ledger model | R8 | If accepted, record it as an explicit accounting decision; otherwise commission the chart of accounts |

---

## 6. Consolidated Workstreams and Acceptance Criteria

No new I-7.x.x.x increments are proposed. Work is grouped into six workstreams that close the gaps above.

### W1 — Migration fidelity and reproducibility
- Correct on-disk 091 parameter order to match live.
- Make on-disk 092 semantics match live (or supersede explicitly with 093 and document that 092 was forward-only).
- Add a forward-only verification migration only if live state must change; otherwise record the divergence.
- **Acceptance:** fresh dev rebuild from baseline applies 082–093 cleanly; `pg_get_functiondef` and ACL hashes for refund/settlement functions match recorded expected values; no protected 088 hash changes.

### W2 — Reconciliation alignment
- Make reconciliation use the canonical references written by the RPCs.
- Add settlement-side checks (executed vs instruction ledger vs confirmation status).
- Add tests that exercise the real reference scheme.
- **Acceptance:** a confirmed payment and a confirmed settlement on a fresh fixture reconcile as `ALIGNED`; a deliberately broken pair reports `MISMATCH_DETECTED`; no false positives on the current pipeline.

### W3 — Refund accounting completion (depends on D1)
- Define and implement ledger posting on refund confirmation (or an explicitly governed post-confirmation accounting step).
- Handle fee reversal, partial refunds, and clearing.
- **Acceptance:** refund confirmation produces a balanced, LA-approved ledger treatment; reconciliation includes refunds; no phantom balances.

### W4 — Provider activation (depends on D2)
- Real adapter for the first authorized provider; signed contract; secrets in the environment.
- Submission worker that calls `submit_refund_execution` and records acceptance/failure.
- Real callback contract and HMAC secret rotation.
- **Acceptance:** sandbox-free end-to-end payment → settlement → refund in a non-production provider sandbox; only provider-confirmed callbacks produce `CONFIRMED`/`EXECUTED`; operator runbook exists.

### W5 — Recovery and finality hardening
- Add governed retry/reissue paths for refund and settlement failures.
- Restrict escrow release-state advances to the confirmation path or privileged roles.
- Align `refund_submit` RBAC with reality.
- **Acceptance:** injected provider failure leaves each workflow in a documented, recoverable state; no state is terminal-without-recovery; unauthorized release attempts fail at the DB.

### W6 — Evidence and data hygiene
- Record a reproducible dev fixture (not the legacy seed) and a live E2E test run.
- Convert key static guards into DB-backed integration tests in a controlled environment.
- **Acceptance:** acceptance report cites a re-runnable test command and a recorded result; dev data matches the current pipeline.

---

## 7. Overall I-7 Acceptance Criteria

### 7.1 Development acceptance (achievable now, internal only)
- [ ] Migrations 082–093 rebuild cleanly from the baseline and match live function/ACL hashes.
- [ ] Payment → escrow lock → settlement instruction → provider confirmation → release works end-to-end on a fresh fixture.
- [ ] Refund request → authorize → prepare → submit → accept → confirm works end-to-end with the settled state machine and no ledger side effects from confirmation.
- [ ] Reconciliation returns `ALIGNED` for valid current data and detects injected mismatches.
- [ ] MODERATOR is denied every financial action and financial read at route and DB layers.
- [ ] Provider failure and duplicate callbacks are idempotent and recoverable.
- [ ] Audit entries exist for every financial mutation.

### 7.2 Production acceptance (blocked until D1/D2 resolved)
- [ ] At least one provider contract is active; adapters are production-ready; no sandbox adapter is reachable.
- [ ] Refund and settlement accounting is LA-approved and reconciled.
- [ ] Real provider E2E (payment, settlement, refund, failure, timeout, duplicate callback) is recorded.
- [ ] Secrets, HMAC rotation, rate limits, and callback replay protection are operational.
- [ ] Scheduled reconciliation and external-ledger sync are running with alerting.
- [ ] Runbooks for failed/ambiguous provider outcomes exist.
- [ ] Security review confirms no direct financial-table writes outside SECDEF RPCs.
- [ ] Data migration/seed plan for production is approved.

**Overall status:** Development: **partially acceptable for internal workflow validation, not for sign-off** (migration drift + reconciliation + refund accounting). Production: **not acceptable / blocked**.

---

## 8. Evidence Appendix

### 8.1 Repository baseline
- Branch `main`; HEAD `37a755f313648ed28bd72b75e9de85b594c10dd6`; `origin/main` 0 ahead / local 1 ahead; 82 porcelain entries including pre-existing untracked reports; no commits made.
- Migrations present: `082_i7_payment_restoration.sql` … `093_i742_refund_confirm_idempotency.sql`.
- Refund routes: `POST/GET /api/refunds`, `POST /api/refunds/[id]/authorize`, `.../reject`, `.../prepare`; no submit route (service_role worker by design).
- Financial routes reviewed: payments initiate/status, settlements, reconciliation, disputes hold/resolution/escalate, webhooks payment/settlement/refunds.

### 8.2 Live migration ledger
- Applied through `20261203083331` = `093_i742_refund_confirm_idempotency`.
- `091` = `20261202140803`; `092` = `20261202140829`.
- Live 091 statements record the corrected signature order `(uuid, varchar, varchar, text, uuid)` — on-disk file differs (see R2).

### 8.3 Key live introspection results
- Financial tables: 8, all RLS enabled.
- Direct grants: `refund_outbound_instructions` and `provider_webhook_events` have none for client/service roles.
- RLS policies: escrow/payment/settlement counterparty SELECT; refund SELECT includes ADMIN/SUPER_ADMIN, creator, participants; no MODERATOR; no write policies for `authenticated` on escrow/settlement despite grants.
- RPC ACLs: `prepare_refund_instruction`→authenticated; `submit_refund_execution`→service_role; `confirm_refund_via_webhook`→service_role; `advance_escrow_state`→postgres only; all SECDEF with pinned `search_path`.
- Audit triggers present on all financial tables; write to `compliance_schema.audit_logs`.

### 8.4 Live data snapshot
- `escrow_records`: 1 — `ESCROW_CLOSED`, `bank_confirmation_status=CONFIRMED`, `external_transaction_ref=NULL`, amount 500000.00 MZN, version 7.
- `payment_intents`: 3 — all `CONFIRMED`.
- `settlement_requests`: 2 — one `PENDING`, one `EXECUTED` (`bank_execution_reference='bank-settle-live-tx-001'`).
- `financial_ledger_entries`: 6 — references `pay-<id>` and `settle-<id>`; executed settlement pair `ALIGNED`, pending settlement pair `PENDING`.
- `refund_instructions`, `refund_outbound_instructions`, `provider_webhook_events`: 0 rows.
- `platform_fee_config`: 5.00.

### 8.5 Test evidence reported (not re-executed by this audit)
- Prior I-7.4.2 report: 14/14 refund lifecycle probes, 35/35 focused tests, 3078/3078 full suite, `tsc` and build clean, executed in rolled-back transactions against dev.
- This audit independently confirms the *schema/ACL/hash* claims but did not re-run the runtime probes.

### 8.6 Files inspected (representative)
- `web/src/infrastructure/migrations/082…093`
- `web/src/infrastructure/services/payment-initiation-service.ts`, `settlement-execution-service.ts`, `refund-authorization-service.ts`, `refund-execution-service.ts`
- `web/src/app/api/payments/initiate/route.ts`, `payments/[id]/status/route.ts`
- `web/src/app/api/settlements/route.ts`, `webhooks/payment/route.ts`, `webhooks/settlement/route.ts`, `webhooks/refunds/route.ts`
- `web/src/app/api/refunds/route.ts` and `[id]/{authorize,reject,prepare}`
- `web/src/app/api/disputes/[id]/{hold,resolution,escalate}`
- `web/src/app/api/reconciliation/[escrowId]/route.ts`
- `web/src/modules/mod-013-financial-infrastructure/domain/services/{ledger-entry-service,reconciliation-service}.ts`
- `web/src/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring.ts`
- `web/src/__tests__/i7-4-2-refund-execution.test.ts`, `i7-fin-01-release-finality.test.ts`
- Live function bodies: `execute_settlement`, `confirm_settlement_via_webhook`, `confirm_payment_via_webhook`, `confirm_refund_via_webhook`, `advance_escrow_state`, `create_settlement_request`, `resolve_dispute_financial_outcome`, `prepare_refund_instruction`, `submit_refund_execution`.

---

**Assessment conclusion:** I-7's authority and finality design is coherent and the protected invariants are intact, but the workflow is not complete: reconciliation is functionally misaligned, migration history is not reproducible, refund accounting is unresolved, failure recovery is incomplete, and real provider execution is blocked. Closure requires W1–W6 and LA decisions D1–D8; no new assessment program is warranted.

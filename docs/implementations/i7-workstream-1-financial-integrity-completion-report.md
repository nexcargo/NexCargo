# I-7 Workstream 1 — Financial Integrity, Reproducibility & Recovery
## Consolidated Completion Report

**Date:** 2026-12-03
**Environment:** Development repository + development Supabase project only
**Branch:** `main` @ `37a755f313648ed28bd72b75e9de85b594c10dd6` (baseline ancestor, `origin/main...HEAD` = `0 1`)
**Authorization:** I-7 Workstream 1 (financial integrity, reproducibility, recovery)
**Not performed:** no production access, no real provider calls, no credentials, no deploy, no commit/push, no destructive reset/clean/stash/checkout/history rewrite.

---

## 1. Executive Summary

Workstream 1 was implemented as a consolidated delivery rather than another discovery pass. The work closes the reproducible-migration defect, the settlement reconciliation reference mismatch, the refund finality/accounting ambiguity, the recovery gap for stranded financial instructions, and the settlement-request caller-scope defect. Protected I-6/I-7 function hashes were re-verified unchanged.

Overall verdict: **substantially complete on the application and development-database layers, with two explicit deferred items** — real provider execution (BLOCKED EXTERNAL) and refund ledger accounting policy (PENDING LA). No provider was activated and no refund ledger entry was invented.

| Area | Classification |
|---|---|
| Migration source correctness and forward repair | **COMPLETE VERIFIED** (source + dev application); fresh empty-DB replay not run by design |
| Settlement reconciliation | **COMPLETE VERIFIED** |
| Refund finality / external confirmation semantics | **COMPLETE VERIFIED** |
| Refund accounting / ledger treatment | **PENDING LA** |
| Escrow authority model review | **COMPLETE VERIFIED** |
| Recovery, retry and idempotency | **COMPLETE VERIFIED** (callable RPCs); scheduler activation **PENDING LA** |
| Access control / ACL / RLS hardening | **COMPLETE VERIFIED** for changed surfaces; `get_escrow_with_details` MODERATOR read **reviewed, unchanged** |
| Real provider refund/settlement execution | **BLOCKED EXTERNAL** |
| Legacy/seeded dev financial rows | **PARTIALLY VERIFIED** — not current-pipeline evidence |
| Full test/type/build verification | **COMPLETE VERIFIED** |

---

## 2. Scope and Authority

In scope:

- Repair the canonical migration sources `091`–`093` so a clean build is internally valid.
- Add a forward-only repair/recovery migration (`094`) and a narrow caller-scope hardening migration (`095`).
- Correct reconciliation references and status interpretation.
- Make refund external confirmation distinct from accounting completion.
- Implement bounded, callable recovery for refunds, settlements and stale webhook claims.
- Remove direct financial DML grants that bypass authoritative RPCs.
- Review webhook HMAC/timestamp/dedup/claim, refund/settlement ACLs, RBAC alignment, and `create_settlement_request` caller scope.
- Verify with focused tests, full Vitest, TypeScript, production build, and changed-file lint.

Out of scope / not authorized:

- Production database or production deployment.
- Real M-Pesa/e-Mola/mKesh/bank/card provider calls.
- Destructive database reset, history rewrite, commit or push.
- Inventing refund accounting rules (fee reversal, clearing, partial-refund or chargeback treatment).

---

## 3. Baseline and Work Preservation

- Baseline HEAD: `37a755f313648ed28bd72b75e9de85b594c10dd6`.
- `origin/main...HEAD` remains `0 1`; no commit was created.
- Existing uncommitted work, untracked reports and generated artifacts were preserved. Working-tree porcelain count after delivery: 91 lines (up only by the files intentionally created/modified by this workstream).
- No existing report or artifact was deleted or overwritten.
- All database changes were additive/forward-only on the development project.

---

## 4. Work Package A — Migration Reproducibility

### 4.1 Canonical source corrections

| File | Defect found | Correction |
|---|---|---|
| `091_i742_refund_outbound_instructions.sql` | `submit_refund_execution` declared a defaulted parameter (`p_provider_submission_reference`) before a required parameter (`p_status`), which PostgreSQL rejects. | Reordered to `p_instruction_id, p_status, p_provider_submission_reference DEFAULT NULL, p_error DEFAULT NULL, p_correlation_id DEFAULT NULL`. Also corrected a misleading `'092 POST'` assertion to `'091 POST'`. |
| `092_i742_refund_external_confirmation.sql` | The `CONFIRMED` idempotency branch was placed after the `ACCEPTED` guard, so a replay could never reach it. | Moved the `CONFIRMED` idempotent branch before the `ACCEPTED` guard, matching the live/`093` behaviour, and added explicit accounting-deferred fields. |
| `093_i742_refund_confirm_idempotency.sql` | Confirmation did not explicitly separate external confirmation from accounting. | Added `accounting_status='DEFERRED'` / `accounting_recognized=false`; failure path now returns the refund to `AUTHORIZED` within the bounded retry model. |

The corrected sources are internally valid PostgreSQL and preserve the intended live semantics. A full empty-database replay was **not** executed because it would require a destructive reset, which is not authorized; this is the only reason the category is not marked fully clean-build verified.

### 4.2 Forward-only repair migration `094`

`094_i7_ws1_financial_integrity_repair.sql`:

- Re-asserts `prepare_refund_instruction` with a bounded failed-attempt limit.
- Re-asserts `confirm_refund_via_webhook` with `CONFIRMED` idempotency before the `ACCEPTED` guard and explicit `accounting_status='DEFERRED'` / `accounting_recognized=false`.
- Adds `recover_refund_instruction` (service-role only, `FAILED` → `PREPARED` re-arm, bounded).
- Adds `recover_failed_settlement_instruction` (authenticated, in-function `SUPER_ADMIN` check, `FAILED` → `PENDING`, no funds moved).
- Adds `recover_provider_webhook_events` (service-role only, bounded stale-claim recovery, exhausted/ambiguous events surfaced for manual review).
- Revokes direct `INSERT/UPDATE/DELETE` on `financial_schema.escrow_records` and `financial_schema.settlement_requests` from `authenticated` and `service_role`, preserving `SELECT`.
- Post-asserts the refund accounting semantics, the recovery ACL boundaries, and the protected I-6/I-7 function hashes.

### 4.3 Forward-only caller-scope migration `095`

`095_i7_ws1_settlement_caller_scope.sql` re-asserts `create_settlement_request` with a caller guard: the caller must be the booking shipper or `ADMIN`/`SUPER_ADMIN`, matching the route's `settlement_create` RBAC and `execute_settlement()`. Contract completion, escrow readiness, active-request and `DISPUTE_HOLD` decision guards are preserved. The RPC remains `SECURITY DEFINER` with a pinned search path and authenticated-only execution.

### 4.4 Applied migrations and file checksums

Applied on the development project:

| Version | Migration |
|---|---|
| `20261203093417` | `094_i7_ws1_financial_integrity_repair` |
| `20261203094431` | `095_i7_ws1_settlement_caller_scope` |

SHA-256 of canonical files:

```
88C6258B02877A9C77004A9E47D9E31D1EAD028092004820CC66DB8235865A0F  091_i742_refund_outbound_instructions.sql
B5EE25B743E94D89F81A89E091C9807D96A2C12E9B33EAB643EF1C3F70798891  092_i742_refund_external_confirmation.sql
92C0600F601008849A375C643133C32850FBCDF1518D17A44C0A3915CBFDF498  093_i742_refund_confirm_idempotency.sql
F41F6D97E92C2B7F5269EB9AC24BF6752EB9B988E45508F0ED77D65CCA4E4B0F  094_i7_ws1_financial_integrity_repair.sql
9B1BAB9DFA275486143D9CCA90C057C4243C601A7373DCBD24BBF485B2CE7D21  095_i7_ws1_settlement_caller_scope.sql
```

**Classification: COMPLETE VERIFIED** (source correctness and development application); fresh empty-DB replay **not run** (destructive reset not authorized).

---

## 5. Work Package B — Settlement Reconciliation

### 5.1 Findings

The prior reconciliation code used legacy references:

- payments: ``pay-${paymentIntentId}`` instead of `TXN-PAY-<payment_intent_id>`;
- settlements: ``settle-${settlementId}`` instead of `TXN-STL-INSTR-<settlement_id>`.

The authoritative RPCs confirmed live write `TXN-PAY-<payment_intent_id>` (`confirm_payment_via_webhook`) and `TXN-STL-INSTR-<settlement_id>` (`execute_settlement` / `confirm_settlement_via_webhook`). The legacy `pay-`/`settle-` rows in the development database are seeded/legacy data, not current-pipeline evidence.

### 5.2 Corrections

- `reconciliation-service.ts` now uses only the canonical references.
- Payment checks require exactly one balanced debit+credit pair and a matching debit amount.
- Settlement checks now distinguish:
  - **issued but unconfirmed** (`APPROVED` + `bank_execution_reference`) → `pendingInstructionCount`, overall `PENDING`, never a mismatch;
  - **externally confirmed** (`EXECUTED`) → requires ledger entries, `reconciliation_status='ALIGNED'`, an external ledger reference, a balanced ledger and a matching amount;
  - **failed** (`FAILED`) → never treated as funds moved; carrying aligned/external evidence is a mismatch.
- `MILESTONE` executions increment `partialReleaseCount` (escrow resolves to `PARTIAL_RELEASE`); `FULL` executions increment `fullReleaseCount` (escrow resolves to `RELEASED`).
- The API route now delegates to `reconcileEscrow()` so route and unit-tested logic cannot drift.
- The route fetches canonical references and now fails closed (HTTP 500) if the ledger query errors instead of silently returning a partial result.
- The route now scopes SHIPPER/TRANSPORTER reads to the escrow's own shipper/transporter; ADMIN/SUPER_ADMIN retain full read.
- `ledger-entry-service.ts` now emits the same canonical references.

No provider or bank evidence is fabricated: an unconfirmed instruction stays `PENDING`.

**Classification: COMPLETE VERIFIED.**

---

## 6. Work Package C — Refund Finality and Accounting Semantics

### 6.1 Finality model (verified)

- `prepare_refund_instruction` leaves the refund `AUTHORIZED`, the outbound instruction `PREPARED`, and reports `funds_moved=false`.
- `submit_refund_execution` (service-role only) moves the instruction to `SUBMITTED`/`ACCEPTED` and the refund to `AWAITING_EXTERNAL_CONFIRMATION`; it never moves funds.
- `confirm_refund_via_webhook` (service-role only) is the sole path to `CONFIRMED`. It validates instruction identity, provider reference, amount, currency and recipient.
- Idempotent replay on a `CONFIRMED` refund returns `refund_already_confirmed`; provider-reference substitution is rejected.
- An explicit provider `FAILED`/`CANCELLED`/`REJECTED` callback now returns the refund to `AUTHORIZED` (instruction `FAILED`), avoiding permanent stranding in `AWAITING_EXTERNAL_CONFIRMATION`.
- External confirmation writes **no ledger entry**. Responses now expose `accounting_status='DEFERRED'` and `accounting_recognized=false`.
- The refund webhook now emits `refundExternallyConfirmed` (not `refundCompleted`) with `externalExecution='PROVIDER_CONFIRMED'`, `accountingStatus` and `accountingRecognized` in the payload, so downstream consumers cannot mistake provider confirmation for accounting completion.

### 6.2 Accounting

Refund accounting (fee reversal, clearing, partial refunds, chargebacks) remains undecided. No ledger entry was invented. This is intentionally isolated as an LA decision.

**Classification: external-confirmation/finality semantics COMPLETE VERIFIED; refund accounting PENDING LA.**

---

## 7. Work Package D — Escrow Authority Model

### 7.1 Runtime caller graph (verified against the development catalog)

- `advance_escrow_state` is executable only by `postgres`; it is an internal helper reached through `SECURITY DEFINER` callers, not a directly callable participant/admin RPC.
- Payment confirmation (`confirm_payment_via_webhook`) is service-role only and is the path that locks escrow funds.
- Settlement instruction (`execute_settlement`) requires an `APPROVED` request, a `COMPLETED` contract, and a participant shipper or `ADMIN`/`SUPER_ADMIN`; it only moves escrow to `RELEASE_ELIGIBLE` and writes `PENDING` fee/payout entries.
- Settlement confirmation (`confirm_settlement_via_webhook`) is service-role only, requires matching instruction reference/amount/currency/recipient, and only then sets ledger entries `ALIGNED` and escrow `RELEASED`/`PARTIAL_RELEASE`.
- `MODERATOR` and `DISPATCHER` are absent from refund actions and from settlement `execute`; `MODERATOR` cannot resolve a financial dispute outcome.
- Direct DML on `escrow_records` and `settlement_requests` was removed from client and service roles; writes must go through the authoritative RPCs.

No MODERATOR/DISPATCHER escalation, no bypass of contract completion and no bypass of `RELEASED` external-confirmation semantics was introduced.

**Classification: COMPLETE VERIFIED.**

---

## 8. Work Package E — Recovery, Retry and Idempotency

### 8.1 Implemented callable recovery

| Function | Caller boundary | Behaviour |
|---|---|---|
| `recover_refund_instruction` | `service_role` only | Re-arms an explicitly `FAILED` instruction (`PREPARED`) and resets the refund to `AUTHORIZED`; bounded by `attempts/max_attempts`. Never marks funds moved. |
| `recover_failed_settlement_instruction` | `authenticated` + in-function `SUPER_ADMIN` | Returns an explicitly `FAILED` settlement to `PENDING`, clears the old instruction reference, requires a written reason, and re-enters the normal approval path. Never moves funds. |
| `recover_provider_webhook_events` | `service_role` only | Reclaims stale `PROCESSING` events within the attempt budget (`FOR UPDATE SKIP LOCKED`), makes them retryable, and reports exhausted/ambiguous events for manual review instead of declaring success. |

### 8.2 Idempotency and bounded retry

- Refund prepare/submit/confirm remain idempotent and attempt-bounded.
- Refund explicit failures no longer strand the refund.
- Settlement failed recovery is bounded by `retry_count < 3`.
- Webhook claims use the durable store's bounded `attempts/max_attempts` and stale-claim reclamation.
- Ambiguous/exhausted outcomes are surfaced, never marked successful.

### 8.3 Scheduler activation

The recovery RPCs are callable, but this environment has no configured scheduler/cron credential for this project. Automatic invocation is **not activated**; activation (scheduler identity, cadence, alert routing) is an LA/operational decision. This is documented rather than invented.

**Classification: recovery mechanics COMPLETE VERIFIED; scheduler activation PENDING LA.**

---

## 9. Work Package F — Security and Access Control

### 9.1 Verified controls

- **Refund confirmation ACL:** `confirm_refund_via_webhook` — `service_role` only; `authenticated`, `anon`, `PUBLIC` denied.
- **Refund submission ACL:** `submit_refund_execution` — `service_role` only.
- **Refund prepare ACL:** `prepare_refund_instruction` — `authenticated` only, with an in-function `ADMIN`/`SUPER_ADMIN` check.
- **Refund recovery ACL:** `recover_refund_instruction` — `service_role` only.
- **Webhook recovery ACL:** `recover_provider_webhook_events` — `service_role` only.
- **Settlement recovery ACL:** `recover_failed_settlement_instruction` — `authenticated` only, with an in-function `SUPER_ADMIN` check (verified to deny a non-SUPER_ADMIN caller).
- **Prepared statement / metadata:** no `PUBLIC` execution on reviewed financial RPCs; pinned `search_path` on all reviewed `SECURITY DEFINER` functions.
- **Direct financial DML:** `authenticated`/`service_role` now hold only `SELECT` on `escrow_records` and `settlement_requests`; financial writes go through RPCs.
- **Webhook ingress:** refund route verifies a mandatory HMAC-SHA-256 signature with constant-time compare, enforces a 5-minute timestamp skew, uses provider-scoped idempotency, and claims events through the durable store before applying the financial effect.
- **RBAC alignment:** reconciliation now scopes participants to their own escrow. `refund_submit` is retained as a documented governance-tier entry but is not wired to any authenticated client route; actual submission is service-role execution only.

### 9.2 `create_settlement_request`

- ACL was already authenticated-only (no `PUBLIC`/`anon`).
- Contract completion, escrow readiness and `DISPUTE_HOLD` decision guards were already present.
- The missing caller-ownership check was added in `095`: booking shipper or `ADMIN`/`SUPER_ADMIN`.
- Verified live: `prosecdef=true`, `proconfig=['search_path=pg_catalog, public']`, `public_exec=false`, `anon_exec=false`, `auth_exec=true`, `svc_exec=false`, scope guard present.

### 9.3 `get_escrow_with_details`

- Authenticated-only, pinned search path, no `PUBLIC`/`anon` execution.
- It permits `MODERATOR` read for oversight. It grants no financial write authority and cannot move funds. It was deliberately left unchanged to preserve its pinned definition and the I-6/I-7 protected hash; the MODERATOR read allowance is recorded as an oversight-only accepted behaviour, not a financial authority.

**Classification: COMPLETE VERIFIED** for changed/verified surfaces; `get_escrow_with_details` MODERATOR read reviewed and unchanged.

---

## 10. Database Evidence (Development Project)

### 10.1 Protected function hashes (unchanged)

```
762a6360e91aed28e439b78664ae74ea  approve_settlement(uuid,uuid)
a0c707f6a7dadb96bf675837bf5025fe  confirm_payment_via_webhook(uuid,varchar,varchar,uuid)
a46b817f5b77e6afa99e64ad31a086f5  initiate_payment_intent(uuid,varchar,uuid)
c32f0e9dda8457837c9a515a024eaffe  accept_and_finalize_contract(uuid,uuid)
587acdd250a4b7cc347fedd91321f736  complete_contract(uuid,uuid)
a3612afc7e9858f365a7db3ac51b9c6c  get_escrow_with_details(uuid)
b07ddb8422d658227283c8421f86ad1a  update_platform_fee_config(numeric,uuid)
30ada0881601c8b9cad81be14966386d  raise_dispute_hold(uuid,text,uuid)
```

These match migration `088`'s pins exactly.

### 10.2 New/changed function definition hashes

```
a03fd0a5ab3cab481d4e020d14e04694  confirm_refund_via_webhook
5a49b606e5adf5494e5ffc7a4e5ae8ea  prepare_refund_instruction
a1d82c57c5ed25ab5e04658097d2c9b4  recover_refund_instruction
98d2ada725b948bd43785cb3a23dfc86  recover_failed_settlement_instruction
5606339d5d5229c21aaaf8a845ebbe4b  recover_provider_webhook_events
1d49a2a010705859c50661cad62c55ed  create_settlement_request
```

### 10.3 ACL verification

Reviewed functions report:

```
confirm_refund_via_webhook           service_role only
prepare_refund_instruction           authenticated only
recover_refund_instruction           service_role only
recover_provider_webhook_events      service_role only
recover_failed_settlement_instruction authenticated only (SUPER_ADMIN in-function)
create_settlement_request            authenticated only (shipper/governance in-function)
get_escrow_with_details              authenticated only
```

Table grants:

```
financial_schema.escrow_records       authenticated: SELECT; service_role: SELECT
financial_schema.settlement_requests  authenticated: SELECT; service_role: SELECT
```

### 10.4 Behavioural transaction checks (rolled back)

- `recover_provider_webhook_events(10,300)` executed successfully as `service_role` and returned `recovered_count=0`, `manual_review_event_ids=[]`.
- The same call as `authenticated` raised `ACCESS_DENIED: recover_provider_webhook_events requires service_role`.
- `recover_refund_instruction(<random uuid>)` as `service_role` passed the auth gate and raised `REFUND_INSTRUCTION_NOT_FOUND`.
- `recover_failed_settlement_instruction(<random uuid>,...)` as `authenticated` non-SUPER_ADMIN raised `ACCESS_DENIED_RECOVERY`.
- All checks were run in transactions rolled back; no fixture data was committed.

### 10.5 Data caveat

Existing development ledger rows use legacy `pay-<uuid>` and `settle-<uuid>` references and include seeded `ESCROW_CLOSED` history. They are **not** evidence of the current pipeline and were not used to claim acceptance. New pipeline writes use the canonical references verified above.

---

## 11. Test and Build Verification

| Check | Command | Result |
|---|---|---|
| Focused tests | `npx vitest run` on four affected suites | **70 passed / 4 files** |
| Full Vitest | `npm run test` | **3096 passed / 145 files** |
| TypeScript | `npx tsc --noEmit` | **passed, no errors** |
| Production build | `npm run build` | **passed; 74/74 pages generated** |
| Changed-file lint | `npx eslint <changed files>` | **0 errors**; 4 pre-existing warnings remain (3 unused imports in `integration-wiring.ts`, 1 unused `makeSr` in `settlement-flow.test.ts`) |

Tests added/updated:

- `src/__tests__/i7-ws1-financial-integrity.test.ts` — migration/source guards, canonical references, recovery RPCs, accounting semantics, caller scope.
- `ledger-and-reconciliation.test.ts` — canonical payment/settlement refs; executed-versus-issued classification; external-evidence requirement; failed-with-evidence mismatch; partial-release counting.
- `settlement-flow.test.ts` — canonical refs and balanced-pair fixture.
- `i7-4-2-refund-execution.test.ts` — updated confirmation semantics (`refundExternallyConfirmed`, accounting fields).

All mocks are labelled/local; no live network calls were made.

**Classification: COMPLETE VERIFIED.**

---

## 12. External Blockers

| Item | Status |
|---|---|
| Real M-Pesa refund/settlement execution | **BLOCKED EXTERNAL** — portal unavailable |
| e-Mola / mKesh contracts | **BLOCKED EXTERNAL** — contracts unverified |
| Bank / card provider confirmation | **BLOCKED EXTERNAL** — provider not configured |
| Live provider/bank evidence for `RELEASED` | **BLOCKED EXTERNAL** — no provider activation authorized |

No `RELEASED` state was produced by this workstream; existing seeded `RELEASED`/`ESCROW_CLOSED` data is not treated as provider evidence.

---

## 13. Deferred LA Decisions

| Decision | Status |
|---|---|
| Refund ledger accounting (fee reversal, clearing, partial refunds, chargebacks) | **PENDING LA** |
| Recovery scheduler identity, cadence and alert routing | **PENDING LA** |
| Provider activation and production onboarding | **BLOCKED EXTERNAL / PENDING LA** |
| MODERATOR read allowance on `get_escrow_with_details` | **Reviewed, unchanged; oversight-only** |

---

## 14. Residual Risks and Exclusions

- A fresh empty-database migration replay was not executed because destructive reset is not authorized. Source validity and development application were verified; a clean-room replay remains a release-gate activity.
- The development database contains legacy/seeded financial rows; reconciliation acceptance is based on the corrected logic and canonical-write catalog, not on legacy data.
- `recover_failed_settlement_instruction` returns a failed settlement to `PENDING` and therefore requires a fresh `SUPER_ADMIN` approval; it does not auto-approve or auto-execute.
- `get_escrow_with_details` still allows `MODERATOR` read. This grants no financial write and was not changed because it is a protected/pinned function. If LA wants MODERATOR excluded from financial reads, that requires an explicit authorization decision and a new pinned hash.
- No accounting entry is created for refunds; any downstream process must treat `accountingStatus='DEFERRED'` as unresolved.

---

## 15. Acceptance Classification and Next Actions

### Final classification

| Workstream item | Classification |
|---|---|
| A — Migration reproducibility (source + dev repair) | **COMPLETE VERIFIED** (clean-room replay not run) |
| B — Settlement reconciliation | **COMPLETE VERIFIED** |
| C — Refund finality | **COMPLETE VERIFIED** |
| C — Refund accounting | **PENDING LA** |
| D — Escrow authority | **COMPLETE VERIFIED** |
| E — Recovery/retry mechanics | **COMPLETE VERIFIED** |
| E — Recovery scheduler activation | **PENDING LA** |
| F — Security/ACL/RLS hardening | **COMPLETE VERIFIED** |
| Real provider execution | **BLOCKED EXTERNAL** |
| Full verification suite | **COMPLETE VERIFIED** |

### Next actions

1. **LA:** decide refund ledger accounting treatment; then implement as a separate, explicitly authorized increment.
2. **LA/Ops:** authorize and configure the recovery scheduler (identity, cadence, alert routing) for the three recovery RPCs.
3. **Release gate:** run a clean-room migration replay on a disposable database when a non-destructive isolated environment is available.
4. **Provider track:** complete provider contracts and activation before any `RELEASED`/refund execution acceptance.
5. **Optional:** if LA decides MODERATOR should not read financial escrow details, schedule a pinned-function change with a full hash/pin update.

**Bottom line:** the financial integrity, reconciliation, refund-finality, recovery and access-control defects in scope are corrected and verified on the development project. The remaining items are external provider execution and explicit LA policy decisions, not unresolved application defects.

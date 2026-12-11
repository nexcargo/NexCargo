# NEXCARGO — I-7.4.2: Refund Execution & External Confirmation

**Status:** COMPLETE (implementation + development verification)
**Scope:** I-7.4.2 only — builds on I-7.4.1
**Branch:** `main` | **HEAD:** `37a755f313648ed28bd72b75e9de85b594c10dd6` (baseline, unchanged)
**Database:** Supabase dev `cvdggspiudmudbbdkjrc`
**Commit/push:** none. All work remains uncommitted in the working tree.

---

## 1. What changed

### 1.1 Migration 091 — Refund Outbound Instructions (`091_i742_refund_outbound_instructions.sql`)

New table `financial_schema.refund_outbound_instructions` (dedicated outbound table, NOT reusing `provider_webhook_events` per Decision 1):

| Column | Purpose |
|---|---|
| `id`, `instruction_reference` | Instruction identity; `RFDI-<uuid>` deterministic ref |
| `refund_id` | FK → `financial_schema.refund_instructions(id)` |
| `provider` | Provider name (opaque, 1..50 chars) |
| `provider_submission_reference` | Provider's acceptance reference (distinct from execution ref) |
| `provider_execution_reference` | Provider's execution confirmation reference |
| `status` | `PREPARED / SUBMITTED / ACCEPTED / CONFIRMED / FAILED / REJECTED` |
| `attempts` / `max_attempts` / `next_attempt_at` | Bounded retry tracking |
| `claimed_by` / `claimed_at` | Worker claim for crash recovery |
| `last_error` / `payload` | Error diagnostics + capped sanitised payload |
| `correlation_id` / `version` / `is_deleted` | Audit concurrency |

Constraints:
- `UNIQUE instruction_reference`
- `UNIQUE (refund_id)` where status active (`PREPARED/SUBMITTED/ACCEPTED`) — one active instruction per refund
- `UNIQUE (provider, provider_submission_reference)` — submission dedup
- `UNIQUE (provider, provider_execution_reference)` — execution dedup
- Payload size cap (16 KiB)
- RLS enabled, no policies, all direct table privileges revoked from every role
- Audit trigger `trg_refund_outbound_instructions_financial_audit`

Two SECDEF RPCs (pinned `search_path=pg_catalog, public`):

| RPC | Trust | Grants | Purpose |
|---|---|---|---|
| `prepare_refund_instruction(uuid, varchar, uuid)` | authenticated | authenticated only | ADMIN/SUPER_ADMIN prepare: refund stays AUTHORIZED, instruction becomes PREPARED; idempotent |
| `submit_refund_execution(uuid, varchar, varchar, text, uuid)` | service_role | service_role only | Trusted worker submission: PREPARED/SUBMITTED → SUBMITTED/ACCEPTED/FAILED/REJECTED; ACCEPTED moves refund to AWAITING_EXTERNAL_CONFIRMATION |

### 1.2 Migration 092 — Refund External Confirmation (`092_i742_refund_external_confirmation.sql`)

`confirm_refund_via_webhook(uuid, varchar, varchar, numeric, varchar, uuid, uuid)` — service_role-only:
- Requires `auth.role() = 'service_role'`
- Instruction must be `ACCEPTED`; refund must be `AWAITING_EXTERNAL_CONFIRMATION`
- Validates provider reference, amount, currency, recipient against `refund_instructions` (not against provider claim alone)
- Failure callbacks (`FAILED/CANCELLED/REJECTED`) recorded without regression
- Success sets `external_confirmation_status='CONFIRMED'`, `confirmed_at`, `external_execution_reference`; moves refund to `CONFIRMED` and instruction to `CONFIRMED`
- Post-state assertions verify both rows reached `CONFIRMED`
- **No ledger entry created** — accounting deferred pending LA decision

### 1.3 Migration 093 — Confirmation Idempotency (`093_i742_refund_confirm_idempotency.sql`)

Fixes `confirm_refund_via_webhook` so duplicate confirmation of an already-CONFIRMED refund returns `refund_already_confirmed` (idempotent) instead of failing with `REFUND_INSTRUCTION_NOT_ACCEPTED`. Provider reference substitution is still rejected on confirmed refunds.

### 1.4 Application layer

| File | Purpose |
|---|---|
| `infrastructure/services/refund-execution-service.ts` | Caller-scoped service: `prepare()` (session client) and `submit()` (admin client/service_role). No provider adapter calls. `fundsMoved: false` always. |
| `app/api/refunds/[id]/prepare/route.ts` | POST — RBAC `refund_prepare` (ADMIN/SUPER_ADMIN). Calls `prepare_refund_instruction()`. |
| `app/api/webhooks/refunds/route.ts` | POST — HMAC verification, timestamp freshness, durable ingest/claim/complete cycle, calls `confirm_refund_via_webhook()` via service_role, emits `refundCompleted` only after authoritative confirmation. |
| `integration-wiring.ts` | RBAC: `refund_prepare` and `refund_submit` (ADMIN/SUPER_ADMIN only). MODERATOR absent from all refund actions. |

### 1.5 Complete lifecycle

```
REQUESTED  --(authorize)-->  AUTHORIZED  --(prepare)-->  PREPARED
                                                      |
                                                      | (submit ACCEPTED)
                                                      v
                                              AWAITING_EXTERNAL_CONFIRMATION
                                                      |
                                                      | (confirm COMPLETED)
                                                      v
                                                    CONFIRMED
```

Failure branches: `FAILED`/`REJECTED` at submit or confirm; ambiguous outcomes never become success.

---

## 2. Live migration state

| Version | Name | SHA-256 |
|---|---|---|
| `20261202140803` | `091_i742_refund_outbound_instructions` | `609C124B0FB7F9090BB491A9ED9874A50B00813031D518CF5491ED6A8AF6E83C` |
| `20261202140829` | `092_i742_refund_external_confirmation` | `B5F0874E93A2DB9A09EE06D8D1DB4CA5C18FBE2A0C99FA01E50268CDA136D770` |
| `2026120214XXXX` | `093_i742_refund_confirm_idempotency` | `884DCAE8A370C6F5ECF8C1DE1F112DF672ECB62971F9011072C025DA327D752E` |

Refund RPC definition hashes (live DB):

| Function | Hash | ACL |
|---|---|---|
| `prepare_refund_instruction` | (SECDEF, pinned) | `{postgres=X, authenticated=X}` |
| `submit_refund_execution` | (SECDEF, pinned) | `{postgres=X, service_role=X}` |
| `confirm_refund_via_webhook` | (SECDEF, pinned) | `{postgres=X, service_role=X}` |

RLS enabled on `refund_outbound_instructions`; no direct table privileges for any role. Protected I-6/I-7 function hashes unchanged from 088.

Data state: `refund_instructions=0`, `refund_outbound_instructions=0`, `provider_webhook_events=0` (no refund has been processed end-to-end in dev; verified via rolled-back probes).

---

## 3. Verification evidence

| Check | Result |
|---|---|
| Focused test `src/__tests__/i7-4-2-refund-execution.test.ts` | **35/35 passed** |
| Full Vitest | **144 files / 3078 tests passed** |
| `npx tsc --noEmit` | **clean** |
| `npm run build` | **success**; `/api/refunds/[id]/prepare` and `/api/webhooks/refunds` emitted |
| ESLint on new/changed I-7.4.2 files | **0 errors** |

### 3.1 Rolled-back live functional probes (14/14 PASS)

All inside `BEGIN … ROLLBACK` against the development project; no rows persisted.

1. SUPER_ADMIN creates refund request → `REQUESTED`
2. SUPER_ADMIN authorizes → `AUTHORIZED`
3. MODERATOR cannot prepare → `ACCESS_DENIED`
4. SUPER_ADMIN prepares → `PREPARED`
5. Idempotent prepare → `refund_instruction_exists`
6. Authenticated cannot submit → `UNAUTHORIZED` (service_role required)
7. service_role submits ACCEPTED → `AWAITING_EXTERNAL_CONFIRMATION`
8. Confirm wrong amount → `CONFIRMED_AMOUNT_MISMATCH`
9. Confirm wrong currency → `CONFIRMED_CURRENCY_MISMATCH`
10. Confirm wrong recipient → `CONFIRMED_RECIPIENT_MISMATCH`
11. Correct confirm → `CONFIRMED`
12. Duplicate confirm → `refund_already_confirmed` (idempotent)
13. Provider reference substitution → `PROVIDER_REFERENCE_MISMATCH`
14. Retry after confirmation → `INVALID_INSTRUCTION_STATUS` (no regression)

### 3.2 I-7.4.1 regression guarantees preserved

All I-7.4.1 probes (from prior verification) remain valid:
- Settlement `execute_settlement`/`confirm_settlement_via_webhook`/`create_settlement_request` still reject REFUND
- MODERATOR excluded from all refund/settlement financial paths
- Protected I-6/I-7 function hashes/ACLs unchanged
- `refund_coordinations` per-operation RLS intact

---

## 4. Classification of deliverables

| # | Deliverable | Status | Evidence |
|---|---|---|---|
| 1 | Outbound instruction table (`refund_outbound_instructions`) | Implemented & verified | Migration 091 applied; RLS, grants, indexes, audit trigger verified live |
| 2 | `prepare_refund_instruction()` RPC | Implemented & verified | Migration 091; 14/14 probes pass |
| 3 | `submit_refund_execution()` RPC (service_role) | Implemented & verified | Migration 091; service_role-only verified |
| 4 | `confirm_refund_via_webhook()` RPC (service_role) | Implemented & verified | Migrations 092 + 093; idempotency verified |
| 5 | `/api/refunds/[id]/prepare` route | Implemented & verified | RBAC `refund_prepare`; 35/35 focused tests |
| 6 | `/api/webhooks/refunds` route | Implemented & verified | HMAC + durable cycle; `refundCompleted` event only after confirmation |
| 7 | Refund execution service | Implemented & verified | No provider adapter calls; `fundsMoved: false` |
| 8 | RBAC: `refund_prepare`, `refund_submit` (ADMIN/SUPER_ADMIN) | Implemented & verified | MODERATOR denied; 35/35 focused tests |
| 9 | Refund ledger entries | **DEFERRED** | Accounting decisions deferred to LA (I-7.4.3 scope); no ledger writes by any refund RPC |
| 10 | Provider adapter activation | **BLOCKED** | M-Pesa portal unavailable; e-Mola/mKesh contracts unverified; no production activation |
| 11 | Fee reversal / clearing account / partial refund accounting | **BLOCKED** | LA decisions D4 required; not implemented |

---

## 5. Provider readiness matrix

| Provider | Adapter | Refund method | Production contract | Status |
|---|---|---|---|---|
| M-Pesa | mock only | None | Portal unavailable | BLOCKED |
| e-Mola | mock only | None | Unverified | MISSING |
| mKesh | mock only | None | Unverified | MISSING |
| Bank transfer | None | None | N/A (no API assumed) | MISSING |
| Cards/PSP | None | None | PSP dependencies unknown | MISSING |
| Sandbox | mock | `processRefund()` (in-memory) | N/A | PARTIAL (test only, not activated) |

No real provider calls, endpoints, credentials, or production activation were performed.

---

## 6. Security analysis

| Finding | Severity | Status |
|---|---|---|
| No client path can set `external_confirmation_status`/`confirmed_at` | — | Mitigated (service_role-only RPC) |
| No client can trigger submission | — | Mitigated (service_role-only `submit_refund_execution`) |
| HMAC + timestamp on refund webhook | — | Mitigated (fail closed) |
| Duplicate confirmation is idempotent | — | Mitigated (migration 093) |
| Provider reference substitution rejected | — | Mitigated (092/093) |
| Amount/currency/recipient validated against authorized refund | — | Mitigated (092) |
| No false success from preparation/submission/acceptance | — | Mitigated (`funds_moved: false` until CONFIRMED) |
| No ledger entry (accounting deferred) | — | By design (LA decision) |
| MODERATOR excluded from all refund actions | — | Mitigated (RBAC + RPC enforcement) |

---

## 7. Remaining risks & LA decisions required

| Decision | Options | Recommendation |
|---|---|---|
| D4: Partial refund fee reversal | (a) Reverse proportionally; (b) No reversal | **Defer to LA** — required before ledger implementation |
| D5: Clearing account for external refund | (a) Dedicated `EXTERNAL_REFUND_C`; (b) Recipient account | **Defer to LA** — required before ledger implementation |
| D6: Chargeback/reversal semantics | (a) New negative refund instruction; (b) Reversal entry type | **Defer to LA** — required before ledger implementation |
| D7: Provider contract verification | Wait for M-Pesa portal + e-Mola/mKesh docs | **Required** before any provider adapter activation |

---

## 8. Files in this increment

Added (I-7.4.2):
- `web/src/infrastructure/migrations/091_i742_refund_outbound_instructions.sql`
- `web/src/infrastructure/migrations/092_i742_refund_external_confirmation.sql`
- `web/src/infrastructure/migrations/093_i742_refund_confirm_idempotency.sql`
- `web/src/infrastructure/services/refund-execution-service.ts`
- `web/src/app/api/refunds/[id]/prepare/route.ts`
- `web/src/app/api/webhooks/refunds/route.ts`
- `web/src/__tests__/i7-4-2-refund-execution.test.ts`

Modified (I-7.4.2, in addition to I-7.4.1 modifications):
- `web/src/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring.ts` (added `refund_prepare`, `refund_submit` RBAC)

Preserved from I-7.4.1 (untracked, unmodified):
- `web/src/infrastructure/migrations/089_i741_refund_authority.sql`
- `web/src/infrastructure/migrations/090_i741_refund_coordinations_rls.sql`
- `web/src/infrastructure/services/refund-authorization-service.ts`
- `web/src/app/api/refunds/route.ts`
- `web/src/app/api/refunds/[id]/authorize/route.ts`
- `web/src/app/api/refunds/[id]/reject/route.ts`
- `web/src/__tests__/i7-4-1-refund-authority.test.ts`
- `docs/implementations/i7-4-1-refund-authority-completion-report.md`
- `docs/implementations/i7-4-2-refund-execution-confirmation-discovery.md`

---

**No implementation was committed or pushed.** All changes remain uncommitted in the working tree. The complete I-7.4.2 refund execution and confirmation lifecycle is implemented and verified against the development database, with accounting and provider activation explicitly deferred pending LA decisions.

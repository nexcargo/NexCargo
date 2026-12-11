# I-7 Workstream 3 — Essential Financial Operations and Recovery

**Completion report (development environment only)**

- Date: 2026-12-08
- Repository: `G:\NexCargo\nexcargov2`
- Baseline checkpoint: `430aebaf516aef033f21652790acb4008ce83f91`
- Database: development Supabase project `cvdggspiudmudbbdkjrc`
- Commits created: **none**
- Pushes / deployments / production changes: **none**
- Real provider, bank or card-processor calls: **none**

---

## 1. Scope and authority

This workstream implemented the minimum runtime needed to operate the financial
instruments that already existed after I-7 Workstreams 1 and 2:

| Ref | Requirement | Outcome |
|-|-|-|
| A | Refund submission/execution runtime | Implemented (sandbox only) |
| B | Settlement submission orchestration with finality only on external confirmation | Implemented (sandbox only) |
| C | Controlled reconciliation with persisted exceptions and audit visibility | Implemented |
| D | Background processing/recovery with bounded retries, idempotency and exhausted-attempt visibility | Implemented (on-demand trigger only) |
| E | Webhook hardening without inventing provider signature schemes | Implemented |
| F | Provider configuration/readiness for all six channels | Implemented |
| G | Minimal chargeback/recovery operational interfaces with role boundaries | Implemented (API only) |

Accepted W1/W2 accounting decisions D1–D8 were not reopened. No existing
escrow, settlement, refund, chargeback, recovery or ledger semantics were changed.

---

## 2. Baseline and preserved constraints

- `HEAD` remains `430aebaf516aef033f21652790acb4008ce83f91`; `origin/main..HEAD = 0 2`.
- No commit, push, deploy, reset, revert, clean or stash was performed.
- The pre-existing line-ending-only working-tree entries and unrelated untracked
  artifacts were left untouched.
- `LIVE_PROVIDER_EXECUTION_AUTHORIZED` remains `false`; production adapter stubs
  still throw. No real money can move.
- The eight protected W1/W2 function hashes are unchanged (evidence in §6).

---

## 3. What was implemented

### 3.1 Migration 104 — durable operational state

`web/src/infrastructure/migrations/104_i7_ws3_essential_operations.sql`

Forward-only, development-only. It adds:

**Settlement submission tracking** on the existing `financial_schema.settlement_requests` table:

- `submission_status` (`PENDING`, `SUBMITTED`, `FAILED`, `EXHAUSTED`)
- `submission_attempts`, `max_submission_attempts` (1–20)
- `next_submission_at`, `claimed_by`, `claimed_at`
- `last_submission_error`, `provider_submission_reference`

`provider_submission_reference` is deliberately distinct from
`bank_execution_reference`: the latter remains the authoritative provider
confirmation binding. `approval_status` semantics are unchanged; only
`confirm_settlement_via_webhook()` can set `EXECUTED`.

**Reconciliation exceptions** — a new advisory table
`financial_schema.reconciliation_exceptions` with a closed exception-type list,
severity, status (`OPEN`, `RESOLVED`, `IGNORED`), fingerprint de-duplication,
JSON details capped at 16 KB, RLS (ADMIN/SUPER_ADMIN read only), and the existing
financial audit trigger.

**Service-role-only operational RPCs:**

- `claim_pending_refund_submissions(limit, worker, lease_seconds)`
- `claim_pending_settlement_submissions(limit, worker, lease_seconds)`
- `record_settlement_submission(settlement_id, status, provider_reference, error, correlation_id)`
- `record_reconciliation_exception(escrow_id, type, fingerprint, details, severity, correlation_id)`
- `resolve_reconciliation_exception(exception_id, note, correlation_id)` (ADMIN/SUPER_ADMIN, authenticated)

Both claim RPCs use `FOR UPDATE SKIP LOCKED`, bounded leases, bounded limits and
bounded attempt counters. Exhaustion is recorded, never hidden.

### 3.2 Controlled financial processor

`web/src/infrastructure/services/financial-processor-service.ts`

A request-scoped service (no worker fleet, no new queue, no scheduler daemon):

- **Refunds:** claims `PREPARED` outbound instructions, verifies the refund is
  still `AUTHORIZED`, invokes the registered adapter, then records `ACCEPTED`
  (provider accepted) or `FAILED` (with bounded retry spacing). It never writes
  `CONFIRMED`.
- **Settlements:** claims approved, instructed settlements, resolves the payee
  from the contract → booking → transporter chain, invokes the adapter, then
  records `SUBMITTED` or `FAILED`. It never writes `EXECUTED`. A missing payee
  is a recorded failure, not a fabricated reference.
- **Reconciliation:** selects non-terminal escrows (or explicit `escrowIds`),
  loads canonical inputs, and persists every mismatch plus any
  `MISSING_CONFIRMATION` condition through `record_reconciliation_exception()`.
- **Exhausted visibility:** reports counts of refund instructions at their
  attempt ceiling and settlements in `EXHAUSTED`.
- Provider adapters are only invoked while live execution is unauthorized
  (sandbox mode). If live execution were ever authorized, the automatic
  submission phases disable themselves rather than silently using sandbox.

### 3.3 Shared reconciliation read path

`web/src/modules/mod-013-financial-infrastructure/domain/services/reconciliation-input-service.ts`

The on-demand route and the processor now use one canonical loader, removing
drift risk. `web/src/app/api/reconciliation/[escrowId]/route.ts` was reduced to
participant scoping plus that loader; its response shape is unchanged.

### 3.4 Webhook hardening

`web/src/infrastructure/payments/webhook-verification.ts`

- HMAC-SHA256 verification with constant-time comparison.
- Optional provider-scoped secret `WEBHOOK_SECRET_<PROVIDER>` (canonical provider
  IDs only), falling back to the existing global `WEBHOOK_SECRET`.
- Bounded timestamp window: refunds/settlements require the header; the payment
  route rejects day-old replayed bodies.
- No provider-specific signature algorithm was invented. Unknown providers fall
  back to the global shared-secret scheme.

Applied to `/api/webhooks/payment`, `/api/webhooks/refunds` and
`/api/webhooks/settlement`. Existing durable event claim/ingest/complete and
authoritative confirmation RPC boundaries were preserved.

### 3.5 Provider readiness for all six channels

`web/src/infrastructure/payment-providers/provider-config.ts`

- M-Pesa credential names corrected to the names actually configured:
  `MPESA_API_KEY`, `MPESA_API_SECRET`, `MPESA_PASSKEY`. (The previous
  `MPESA_PUBLIC_KEY` / `MPESA_SERVICE_PROVIDER_CODE` set never matched the
  deployment values, producing a false “credentials absent” result.)
- Added an explicit operator verification flag per provider
  (`PROVIDER_<ID>_VERIFIED`), default false.
- Added `getProviderReadiness()` returning, per provider: channels, effective
  mode, sandbox availability, credential presence/missing names, integration
  verification, live authorization and `productionReady`.
- `GET /api/providers/readiness` (ADMIN/SUPER_ADMIN) reports the six required
  channels: M-Pesa, e-Mola, mKesh, Bank transfer, Visa, Mastercard.
- A sandbox adapter can never promote a channel to configured/verified/live.

### 3.6 Operational interfaces

All are governance-only at the HTTP edge, and the underlying RPCs retain their
own role checks:

- `GET/POST /api/financial-operations` — operational summary and one controlled
  processor run (ADMIN/SUPER_ADMIN).
- `POST /api/chargebacks/:id/decision` — calls `decide_chargeback()`.
- `POST /api/recovery/:id/receipts` — requires ADMIN/SUPER_ADMIN and external
  evidence, then calls the service-role-only `record_recovery_receipt()`.
- `POST /api/reconciliation/exceptions/:id/resolve` — requires ADMIN/SUPER_ADMIN
  and a resolution note.

MODERATOR is absent from every added resource and action. No dashboards were
built.

---

## 4. Database evidence (development project)

Migration recorded in `supabase_migrations.schema_migrations` (applied in three
ordered statements of the single file, plus a post-assertion statement).

Privilege probe results:

| Check | Result |
|-|-|
| `service_role` EXECUTE on refund/settlement claim RPCs | true |
| `authenticated`/`anon` EXECUTE on claim RPCs | false |
| `service_role` EXECUTE on `record_settlement_submission` | true |
| `authenticated` EXECUTE on `record_settlement_submission` | false |
| `service_role` EXECUTE on `record_reconciliation_exception` | true |
| `authenticated` EXECUTE on `record_reconciliation_exception` | false |
| `authenticated` EXECUTE on `resolve_reconciliation_exception` | true |
| `service_role` EXECUTE on `resolve_reconciliation_exception` | false |
| RLS enabled on `reconciliation_exceptions` | true |
| `authenticated` SELECT / INSERT on exceptions table | true / false |
| `anon` SELECT on exceptions table | false |

Behavioural probes (rolled back, no data retained):

- A `service_role` claim call returned zero rows (no eligible work) without error.
- An `authenticated` call to `record_settlement_submission` and to
  `claim_pending_refund_submissions` was denied by function privileges.
- A non-governance authenticated caller received `ACCESS_DENIED` from
  `resolve_reconciliation_exception`.

No financial row counts changed: ledger 6, payment intents 3, settlements 2,
refunds 0, refund outbound 0, chargebacks 0, recovery obligations 0, webhook
events 0.

> Note: the development database already contained seeded `CONFIRMED` payment
> intents and one `EXECUTED` settlement before this workstream. They are seed
> data, not provider integration evidence, and were not produced by this work.

---

## 5. Protected-function integrity

All eight pinned hashes still match migration 088/100:

| Function | MD5 |
|-|-|
| `approve_settlement` | `762a6360e91aed28e439b78664ae74ea` |
| `confirm_payment_via_webhook` | `a0c707f6a7dadb96bf675837bf5025fe` |
| `initiate_payment_intent` | `a46b817f5b77e6afa99e64ad31a086f5` |
| `accept_and_finalize_contract` | `c32f0e9dda8457837c9a515a024eaffe` |
| `complete_contract` | `587acdd250a4b7cc347fedd91321f736` |
| `get_escrow_with_details` | `a3612afc7e9858f365a7db3ac51b9c6c` |
| `update_platform_fee_config` | `b07ddb8422d658227283c8421f86ad1a` |
| `raise_dispute_hold` | `30ada0881601c8b9cad81be14966386d` |

No LA review was required for a protected-function change.

---

## 6. Channel classification (as of this report)

No channel is reported live. Classification is derived from configuration and
an explicit verification flag, never from the existence of a sandbox adapter.

| Channel | Provider | Classification | Credentials | Integration verified | Production ready |
|-|-|-|-|-|-|
| M-Pesa | MPESA | `SANDBOX_ONLY` | No (dev runtime) | No | No |
| e-Mola | EMOLA | `SANDBOX_ONLY` | No | No | No |
| mKesh | MKESH | `SANDBOX_ONLY` | No | No | No |
| Bank transfer | BANK_TRANSFER | `SANDBOX_ONLY` | No | No | No |
| Visa | CARD | `SANDBOX_ONLY` | No | No | No |
| Mastercard | CARD | `SANDBOX_ONLY` | No | No | No |

External blockers unchanged: no verified provider contract, callback
specification, credential set, fee schedule or bank onboarding exists in the
repository or deployment. `.env.production` contains only Supabase keys.
Webhook secrets are not configured in checked-in files, so callbacks fail closed.

---

## 7. Verification evidence

| Check | Result |
|-|-|
| Focused WS3 tests | 16 passed (webhook 9, processor 6, readiness 5; overlaps counted by run) |
| Full Vitest suite | **149 files / 3127 tests passed** |
| `npx tsc --noEmit` | exit 0 |
| ESLint on all changed/new TS files | 0 errors (3 pre-existing warnings in `integration-wiring.ts`) |
| `npm run build` | compiled successfully; new routes emitted |
| `git diff --check` | exit 0 (line-ending notices only) |
| Protected hashes | 8/8 match |
| DB privilege probes | pass (see §4) |

New/updated tests:

- `web/src/__tests__/i7-ws3-webhook-verification.test.ts`
- `web/src/__tests__/i7-ws3-financial-processor.test.ts`
- `web/src/__tests__/i7-ws3-provider-readiness.test.ts`
- Updated static assertions in five existing tests that referenced the removed
  inline HMAC helper or the old M-Pesa credential names. Test intent was
  preserved; only the implementation reference changed.

---

## 8. Implemented vs sandbox-tested vs externally verified vs production-ready

| Capability | Implemented | Sandbox-tested | Externally verified | Production-ready |
|-|-|-|-|-|
| Refund submission runtime | Yes | Yes (mocked adapter + failure path) | No | No |
| Refund external confirmation | Pre-existing | No provider evidence | No | No |
| Settlement submission runtime | Yes | Yes (mocked adapter) | No | No |
| Settlement external confirmation | Pre-existing | No provider evidence | No | No |
| Bounded retries / exhausted visibility | Yes | Yes | n/a | No (no scheduler) |
| Reconciliation exceptions | Yes | Yes (unit + DB privilege probes) | No | No |
| Webhook hardening | Yes | Yes | No (no real callbacks) | No |
| Six-channel readiness reporting | Yes | Yes | No | No |
| Chargeback decision interface | Yes | Unit/route static | No | No |
| Recovery receipt interface | Yes | Unit/route static | No | No |
| Operator dashboards | No (deliberately out of scope) | n/a | n/a | No |

Nothing in this workstream is externally verified or production-ready.

---

## 9. Required LA decision — Escrow Intervention Request (ESS-001F §§15.6–15.10)

Reviewed §§15.6–15.10 of
`docs/ess/ess-001-appendix-f-financial-integration-architecture.md`.

- §15.6 defines a **closed list of six eligibility triggers** and a recording
  requirement (trigger, evidence, reasons, scope, intended action).
- §15.7 explicitly states the EIR is a **logical architecture only**: it creates
  no table, schema, column, API, RLS/RPC structure, runtime workflow or UI.
- §15.8 defines lifecycle and transitions; §15.9 defines Tier 1/2/3 authority
  and an unresolved Tier 3 independent-approval mechanism; §15.10 defines
  append-only history and records two registered events, with four transitions
  still requiring architecture approval.

**Decision required from the Lead Architect:** whether I-7 should implement the
EIR now, and if so, authorize the physical structure (table/API/RPC), the
independent-approval mechanism for SUPER_ADMIN-initiated requests (Tier 3), the
four unregistered transition events, and the quantitative approval thresholds.
Until that decision exists, implementing EIR would contradict §15.7. This
workstream therefore did **not** create EIR storage, APIs or UI, and continued
with unrelated required work.

---

## 10. Remaining / deferred requirements and acceptance assessment

### Genuinely remaining for later workstreams

1. **Real provider execution** — adapters, credentials, contract verification,
   callback specifications and bank onboarding remain BLOCKED EXTERNAL.
2. **Scheduled financial processing** — the processor is on-demand only. No
   financial pg_cron job was added; doing so requires an operational decision and
   a safe scheduling credential.
3. **Refund/settlement provider integration tests** — no real callback has ever
   been received (`provider_webhook_events` remains 0).
4. **Operator UI** — no financial operations dashboard; APIs only.
5. **EIR** — see §9.
6. **Clean-database replay** — not authorized and not performed.
7. **PROMPT 2 reconciliation** — PROMPT 2 references an
   `escrow_intervention_requests` table; this was not created because §15.7
   forbids it without the LA decision above.

### I-7 acceptance assessment

- Workstream 1: accepted (unchanged).
- Workstream 2: accepted (unchanged).
- Workstream 3: **implemented in the development environment and internally
  verified**, but **not accepted as production-complete** because external
  provider verification, real-money execution, scheduling and the EIR decision
  remain open.
- **I-7 overall remains incomplete / not production-ready.**

No functionality was reported live merely because a sandbox adapter exists.

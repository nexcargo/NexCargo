# NEXCARGO — I-7.4.2: External Refund Execution & Confirmation Discovery

**Status:** Read-only discovery complete — awaiting LA authorization to implement.
**Repository:** `G:\NexCargo\nexcargov2`
**Branch:** `main` | **HEAD:** `37a755f313648ed28bd72b75e9de85b594c10dd6`
**Database:** Supabase dev `cvdggspiudmudbbdkjrc`
**Executed:** Strictly read-only — no file edits, no DB mutations, no provider calls.

---

## 1. Current-State Verification (VERIFIED)

### 1.1 Migration status (live DB confirmed)

| Migration | Name | Applied (live) | Purpose |
|---|---|---|---|
| 085 | `i721_provider_webhook_foundation` | YES | `financial_schema.provider_webhook_events` + 3 SECDEF ingest/claim/complete RPCs (service_role-only) |
| 086 | `i731_dispute_authority` | YES | `resolve_dispute_financial_outcome()` — dispute decisions record obligation, no release |
| 087 | `i732_escrow_transition_authority` | YES | `advance_escrow_state()` hardening — RELEASED/PARTIAL_RELEASE requires EXECUTED settlement |
| 088 | `i7_fin01_release_finality` | YES | Settlement = instruction (PENDING ledger) + `confirm_settlement_via_webhook()` completion (service_role-only) |
| 089 | `i741_refund_authority` | YES | `financial_schema.refund_instructions` table + create/authorize/reject RPCs; REFUND removed from settlement path |
| 090 | `i741_refund_coordinations_rls` | YES | Per-operation RLS on `refund_coordinations`, MODERATOR removed |

All six migrations are applied in the live dev database (`supabase_migrations.schema_migrations` confirms versions 085–090 present, in order).

### 1.2 What I-7.4.1 already delivers (VERIFIED)

- **`financial_schema.refund_instructions`** table exists with columns: `id`, `refund_reference`, `escrow_id`, `payment_intent_id`, `dispute_id`, `refund_type`, `amount`, `currency`, `recipient_id`, `status`, `idempotency_key`, `authorized_by/at`, `rejected_by/at/reason`, `external_execution_reference`, `external_confirmation_status`, `confirmed_at`, `created_by`, `updated_by`, `correlation_id`, `is_deleted`, `version`, `created_at`, `updated_at`.
- Status CHECK includes: `REQUESTED`, `AUTHORIZED`, `REJECTED`, `AWAITING_EXTERNAL_CONFIRMATION`, `CONFIRMED`, `FAILED`.
- Confirmation columns (`external_execution_reference`, `external_confirmation_status`, `confirmed_at`) are present but **unreachable** from creation/authorization RPCs.
- `create_refund_request()` — REQUESTED only, bounded by original CONFIRMED payment intent + remaining refundable balance, idempotency key, dispute reference preserved. **No funds moved.**
- `authorize_refund_request()` / `reject_refund_request()` — ADMIN/SUPER_ADMIN enforced inside the RPC; no ledger/escrow writes.
- REFUND rejected by `create_settlement_request()`, `execute_settlement()`, `confirm_settlement_via_webhook()`.
- RLS enabled; `SELECT` only granted; audit trigger attached.
- Refund API routes: `POST /api/refunds`, `POST /api/refunds/[id]/authorize`, `POST /api/refunds/[id]/reject`.
- RBAC: `refund_request`, `refund_read`, `refund_authorize`, `refund_reject`; MODERATOR absent everywhere.

### 1.3 Supporting infrastructure already present (VERIFIED)

- `financial_schema.provider_webhook_events` table: durable inbound event store with `(provider, provider_event_id)` uniqueness, status (`RECEIVED`/`PROCESSING`/`PROCESSED`/`FAILED`/`IGNORED`), attempts, `next_attempt_at`, `claimed_by/at`, payload capped at 16 KiB. RLS enabled with **no policies** — no direct table access for any role.
- SECDEF RPCs `ingest_provider_webhook_event()`, `claim_provider_webhook_event()`, `complete_provider_webhook_event()` — service_role-only, claim pattern (`FOR UPDATE SKIP LOCKED`, stall timeout).
- `analytics_schema.event_store` + `analytics_schema.event_consumer_state` — outbound domain event store + per-consumer delivery state (existing, separate from inbound provider webhook store).
- `confirm_payment_via_webhook()` — service_role-only, confirms payments (funding), not refunds.
- Settlement webhook route `/api/webhooks/settlement`: HMAC verification, timestamp freshness, durable ingest/claim/complete cycle, `confirm_settlement_via_webhook()` call, `settlementCompleted` event emission.
- Sandbox adapter (`SandboxPaymentProvider`) implements `processRefund()` but `isProductionReady = false`; in-memory only, not durable, no webhook ingestion.
- Mobile-money adapters (M-Pesa, e-Mola, mKesh) — mock/sandbox, no refund methods, no production credentials.

### 1.4 Live database data state (VERIFIED)

| Table | Count |
|---|---|
| `refund_instructions` | 0 |
| `provider_webhook_events` | 0 |
| `settlement_requests` (not deleted) | 2 (0 REFUND) |
| `escrow_records` | 1 (`ESCROW_CLOSED`) |
| `payment_intents` | 3 (all CONFIRMED, MZN 500000) |
| `financial_ledger_entries` | 6 |

No refund has ever been requested in dev. No provider webhook event has ever been ingested.

---

## 2. Refund Lifecycle State-Transition Matrix

| # | Stage | Authoritative DB state | Permitted actor | Required evidence | API/RPC boundary | Audit/event record | Idempotency & concurrency | Failure & recovery |
|---|---|---|---|---|---|---|---|---|
| 1 | **Refund requested** | `refund_instructions.status='REQUESTED'`, `external_execution_reference=NULL` | Escrow participant (shipper/transporter) or ADMIN/SUPER_ADMIN | Escrow exists, contract completed, payment intent CONFIRMED, amount ≤ remaining refundable balance, idempotency key unique | `POST /api/refunds` → `create_refund_request()` SECDEF | Audit trigger (`audit_financial_change`) on INSERT; `created_by` recorded | Row locks on escrow + payment intent + idempotency key; idempotent replay by same caller+key | Rejected with structured error; no state change |
| 2 | **Refund authorized** | `status='AUTHORIZED'`, `authorized_by`, `authorized_at` set | ADMIN/SUPER_ADMIN only | Refund in REQUESTED; payment still CONFIRMED; amount still ≤ remaining balance | `POST /api/refunds/[id]/authorize` → `authorize_refund_request()` SECDEF | Audit trigger on UPDATE; `authorized_by/at` recorded | Row lock on refund row; idempotent on already-AUTHORIZED | Rejected if state changed; no funds moved |
| 3 | **Instruction prepared** | `status='AWAITING_EXTERNAL_CONFIRMATION'` (MISSING — no RPC sets this) | ADMIN/SUPER_ADMIN (MISSING RPC) | Authorized refund; provider instruction reference generated | **MISSING:** `prepare_refund_instruction()` / submit RPC | **MISSING:** durable outbound instruction record | Distributed lock / instruction reference uniqueness | Retry-safe instruction reference |
| 4 | **Instruction submitted externally** | `external_execution_reference` set (provider ref), `status` remains AWAITING (MISSING RPC) | Trusted service-role worker (MISSING) | Provider accepted the refund submission (provider-specific) | **MISSING:** outbound submission RPC/adapter | **MISSING:** `refund_outbound_instructions` table + attempt log | Unique internal + external reference pair; idempotency key prevents duplicate submission | Retry with backoff; bounded attempts; stall reclaim |
| 5 | **Provider acceptance acknowledged** | Outbound record status = ACCEPTED (MISSING table) | Service-role worker | Provider returned acceptance (not execution confirmation) | **MISSING:** provider-specific acceptance handler | Outbound instruction audit + attempt record | Idempotent on provider reference | Transient errors retry; permanent errors → FAILED |
| 6 | **Execution confirmed externally** | `external_confirmation_status='CONFIRMED'`, `confirmed_at` set | service_role-only webhook (MISSING RPC) | Authenticated callback matching internal instruction ref + amount + currency + recipient | **MISSING:** `confirm_refund_via_webhook()` RPC | Durable inbound webhook event + audit trigger | Idempotent by `(provider, provider_event_id)`; no regression after CONFIRMED | Late/duplicate/conflicting callbacks rejected or ignored |
| 7 | **Refund financially completed** | Ledger entries ALIGNED; `status='CONFIRMED'` (MISSING ledger writes) | No direct actor — automatic consequence of stage 6 | External confirmation evidence bound to authorized refund | **MISSING:** ledger promotion RPC | Ledger entries + audit + event (`refundCompleted`) | Double-entry balance check; idempotent promotion | Failed promotion → retry; never partial |

**Key gap:** Stages 3–7 have no database tables, RPCs, API routes, or service code. The `refund_instructions` table has the *columns* for external execution (`external_execution_reference`, `external_confirmation_status`, `confirmed_at`) but no code path can write them.

---

## 3. Provider-Independent Architecture Proposal

### 3.1 Core design principle

**Locally prepared instruction ≠ externally submitted refund.** Every stage after authorization must be explicitly gated on external evidence. The architecture must:

1. **Durable outbound instruction store** — a `refund_outbound_instructions` table (or equivalent) that records each submission attempt with internal instruction reference, provider reference, provider, status, attempts, and next attempt time.
2. **Unique internal + external references** — internal `refund_reference` (already `RFD-<uuid>`) plus provider-specific `external_execution_reference` written only after provider acceptance.
3. **Service-role-only submission** — outbound submission runs under `service_role` (trusted worker), never from client or authenticated user context.
4. **Authenticated callback ingestion** — HMAC-verified webhook ingress (pattern from `/api/webhooks/settlement`), ingested into `provider_webhook_events`, claimed, processed, completed.
5. **Confirmation validation** — amount, currency, recipient matched against the authorized `refund_instructions` row; provider reference bound to internal instruction reference.
6. **No success inference** — failed/rejected/timed-out/ambiguous outcomes never interpreted as success; manual investigation path for ambiguous results.

### 3.2 Component boundaries

| Component | Responsibility | Trust boundary |
|---|---|---|
| `refund_instructions` (existing) | Authorization record; stage 1–2 authority | Authenticated user → SECDEF RPC |
| `refund_outbound_instructions` (NEW) | Durable outbound submission log; stages 3–5 | Service-role worker only |
| `provider_webhook_events` (existing) | Inbound provider callback durable store; stages 6 | service_role ingest/claim/complete |
| `confirm_refund_via_webhook()` (NEW RPC) | Authoritative confirmation; stage 6–7 | service_role only |
| Ledger promotion (NEW) | Align refund ledger entries on confirmation | Inside confirmation RPC, atomic |
| Provider adapters (existing sandbox/mock) | Provider-specific submission + webhook parsing | `isProductionReady=false` today |
| Webhook route (NEW) | `/api/webhooks/refunds` — HMAC + durable cycle | External provider → service_role |

### 3.3 Reuse vs. new

- **Reuse:** `provider_webhook_events` ingest/claim/complete RPCs (085), settlement webhook route pattern, `audit_financial_change` trigger, `effective_user_role()` resolver, idempotency key pattern.
- **New:** `refund_outbound_instructions` table, `prepare_refund_instruction()` / `submit_refund_execution()` RPCs, `confirm_refund_via_webhook()` RPC, `/api/webhooks/refunds` route, refund submission service, ledger promotion logic.

---

## 4. Database and Migration Requirements

### 4.1 New table: `financial_schema.refund_outbound_instructions`

| Column | Type | Constraint | Purpose |
|---|---|---|---|
| `id` | UUID | PK, default gen_random_uuid() | Instruction attempt identity |
| `refund_id` | UUID | FK → `refund_instructions(id)` | Link to authorized refund |
| `instruction_reference` | VARCHAR(64) | NOT NULL UNIQUE | Deterministic internal instruction ref (e.g. `RFDI-<uuid>`) |
| `provider` | VARCHAR(50) | NOT NULL | Provider issuing the refund (MPESA, MKESH, EMOLA, CARD, BANK_TRANSFER) |
| `provider_reference` | VARCHAR(255) | NULL initially | Provider's acceptance reference; set after provider accepts |
| `provider_execution_reference` | VARCHAR(255) | NULL | Provider's execution reference; set after external confirmation |
| `status` | VARCHAR(20) | NOT NULL CHECK | `PREPARED` / `SUBMITTED` / `ACCEPTED` / `CONFIRMED` / `FAILED` / `REJECTED` |
| `attempts` | INTEGER | NOT NULL DEFAULT 0, CHECK >= 0 | Submission attempt count |
| `max_attempts` | INTEGER | NOT NULL DEFAULT 5, CHECK 1..20 | Bounded retries |
| `next_attempt_at` | TIMESTAMPTZ | NOT NULL DEFAULT now() | Worker scheduling |
| `claimed_by` / `claimed_at` | VARCHAR/TIMESTAMPTZ | NULL | Worker claim (crash recovery) |
| `last_error` | TEXT | NULL | Last provider/submission error |
| `payload` | JSONB | NOT NULL DEFAULT '{}', size-capped | Sanitised submission payload |
| `correlation_id` | UUID | NULL | Trace linkage |
| `created_at` / `updated_at` | TIMESTAMPTZ | NOT NULL DEFAULT now() | Audit |
| `version` | INTEGER | NOT NULL DEFAULT 1 | Optimistic concurrency |
| `is_deleted` | BOOLEAN | NOT NULL DEFAULT FALSE | Soft delete |

Constraints:
- `UNIQUE (refund_id, instruction_reference)` — one instruction per refund attempt
- `UNIQUE (provider, provider_reference)` when provider_reference is not null — provider dedup
- RLS enabled, no policies (service_role-only via RPCs)
- Audit trigger `audit_financial_change()`

### 4.2 New RPCs

| RPC | Trust | Purpose |
|---|---|---|
| `prepare_refund_instruction(p_refund_id, p_provider, p_correlation_id)` | authenticated (ADMIN/SUPER_ADMIN via RBAC) | Move AUTHORIZED → AWAITING_EXTERNAL_CONFIRMATION; generate deterministic instruction reference; idempotent |
| `submit_refund_execution(p_instruction_id, p_correlation_id)` | service_role | Call provider adapter `processRefund()`; record provider reference; move SUBMITTED→ACCEPTED or FAILED |
| `confirm_refund_via_webhook(p_instruction_id, p_provider_reference, p_callback_status, p_confirmed_amount, p_confirmed_currency, p_recipient_id, p_correlation_id)` | service_role | Authoritative confirmation; validate amount/currency/recipient against `refund_instructions`; set `external_confirmation_status='CONFIRMED'` + `confirmed_at`; promote ledger entries to ALIGNED |

### 4.3 Ledger treatment

Authorization (stage 2) creates **no ledger entry**. Ledger entries are created at stage 6 (confirmation) as double-entry pairs reflecting the refund movement, promoted from PENDING to ALIGNED atomically with confirmation.

---

## 5. API/Service/RPC Requirements

### 5.1 New API routes

| Route | Method | Auth | Purpose |
|---|---|---|---|
| `/api/refunds/[id]/submit` | POST | ADMIN/SUPER_ADMIN (`refund_submit`) | Prepare + submit refund instruction externally (stages 3–4) |
| `/api/webhooks/refunds` | POST | service_role (HMAC) | Authenticated provider callback ingestion (stage 6) |
| `GET /api/refunds` | Extended | `refund_read` | Add `external_execution_reference`, `external_confirmation_status`, `confirmed_at` to read |

### 5.2 New service

`RefundExecutionService` (caller-scoped, no admin client):
- `prepareInstruction(refundId, provider)` → calls `prepare_refund_instruction()` RPC
- `submitInstruction(instructionId)` → calls `submit_refund_execution()` RPC (service-role context)
- No provider adapter calls from the authenticated user path; submission is service-role-only.

### 5.3 RBAC additions

| Resource | Action | Roles |
|---|---|---|
| `refund_submit` | submit | ADMIN, SUPER_ADMIN |

MODERATOR remains absent from all refund resources/actions.

---

## 6. Ledger and Accounting Assessment

### 6.1 When ledger entries should be created

- **Authorization (stage 2):** NO ledger entry. Confirmed by `authorize_refund_request()` comment ("no ledger entry"). **VERIFIED.**
- **Instruction preparation/submission (stages 3–5):** PENDING ledger entries (analogous to settlement `execute_settlement()` which writes PENDING entries). **MISSING** — no refund ledger logic exists.
- **Confirmation (stage 6–7):** ALIGNED ledger entries, promoted atomically with `external_confirmation_status='CONFIRMED'`. **MISSING.**

### 6.2 Proposed debit/credit treatment (for LA approval — UNRESOLVED)

A refund reverses a previously confirmed payment. Proposed double-entry (amount X, currency C):

| Entry | Sequence | Debit/Credit | Amount | Source | Destination | Entry type | Status |
|---|---|---|---|---|---|---|---|
| 1 | 1 | DEBIT | X | PLATFORM_REVENUE_C | AVAILABLE_FUNDS_<escrow> | REFUND_FEE_REVERSAL | PENDING→ALIGNED |
| 2 | 2 | CREDIT | X | AVAILABLE_FUNDS_<escrow> | REFUND_PAYABLE_<escrow> | REFUND | PENDING→ALIGNED |
| 3 | 3 | DEBIT | X | REFUND_PAYABLE_<escrow> | EXTERNAL_REFUND_C | REFUND | PENDING→ALIGNED |
| 4 | 4 | CREDIT | X | EXTERNAL_REFUND_C | <recipient_account> | REFUND | PENDING→ALIGNED |

**Unresolved accounting decisions for LA approval:**
1. Whether the platform fee originally taken should be reversed proportionally for partial refunds.
2. Whether `EXTERNAL_REFUND_C` (external refund clearing account) is the correct destination, or whether recipient should be a specific account.
3. Whether a partial refund reduces the remaining refundable balance by the authorized amount or only the confirmed amount (risk: over-refund if authorization exceeds confirmation).
4. How reversed refunds (chargebacks) are represented — a new refund instruction with negative semantics, or a reversal entry.

### 6.3 Balance and audit integrity

- Every confirmation must preserve double-entry balance (SUM(debit) = SUM(credit)) for the refund transaction reference — same pattern as `confirm_settlement_via_webhook()` post-state assertion.
- Audit trigger `audit_financial_change()` already attached to `refund_instructions`; should also attach to `refund_outbound_instructions`.
- `refund_instructions.status='CONFIRMED'` requires `external_confirmation_status='CONFIRMED'` + `confirmed_at` + `external_execution_reference` (existing CHECK constraint) — this prevents financially completed refunds without external evidence.

---

## 7. Security and Failure-Mode Findings

| # | Finding | Severity | Evidence | Classification |
|---|---|---|---|---|
| S1 | No RPC exists to set `external_execution_reference` / `external_confirmation_status` / `confirmed_at` — confirmation columns are unreachable. | Critical | Migration 089 defines columns but only `create_refund_request`/`authorize_refund_request`/`reject_refund_request` RPCs exist; none write confirmation columns. | VERIFIED (gap) |
| S2 | No durable outbound instruction table — submission state cannot survive restart or be retried safely. | High | No table in `financial_schema` or `logistics_schema` for outbound refund instructions; only `provider_webhook_events` (inbound). | VERIFIED (gap) |
| S3 | Sandbox adapter `processRefund()` is in-memory, `isProductionReady=false`, and not connected to any durable submission log. | Medium | `sandbox-adapter.ts` lines 132-163: in-memory `payments` Map, no persistence. | VERIFIED |
| S4 | Mobile-money adapters (M-Pesa, e-Mola, mKesh) have no `processRefund` method at all — only `initiatePayment`/`queryTransaction`/`processWebhook`. | High | `grep 'refund|Refund'` in mod-011-platform-integration returns no matches. | VERIFIED |
| S5 | `/api/webhooks/settlement` pattern exists but no `/api/webhooks/refunds` route — no authenticated refund callback ingestion path. | High | Only settlement webhook route exists; no refund webhook route in `src/app/api/webhooks/`. | VERIFIED (gap) |
| S6 | Client could theoretically supply `external_execution_reference` via the refund read/update path if a future update RPC is added without field gating. | Medium | `FORBIDDEN_CLIENT_REFUND_FIELDS` exists only on the create route; no update route exists yet. | PARTIAL (mitigated today, risk on extension) |
| S7 | `service_role` is used by the settlement webhook to call `confirm_settlement_via_webhook()` via direct HTTP fetch with `SUPABASE_SERVICE_ROLE_KEY` — same pattern would be needed for refund confirmation but no route exists. | Medium | `settlement/route.ts` lines 206-231: direct fetch with service role key. | PARTIAL (pattern proven, not applied to refunds) |
| S8 | No idempotency between outbound submission and inbound confirmation — a provider could submit, fail to record the reference, and retry, causing duplicate execution. | High | No `(provider, provider_reference)` uniqueness on a refund outbound table; only `provider_webhook_events` has provider-level dedup. | VERIFIED (gap) |
| S9 | No timeout / ambiguous-result recovery — a submission that gets no provider response has no defined escalation or manual-investigation state. | Medium | No `next_attempt_at`/`claimed_by` pattern exists for refund outbound submissions. | VERIFIED (gap) |

### 7.1 Failure modes requiring design

- **Duplicate submission:** Same instruction reference retried → must use provider idempotency key + unique constraint on `(provider, provider_reference)`.
- **Late callback:** Confirmation arrives after refund already marked FAILED → must not regress to CONFIRMED (same pattern as settlement "ignored failure after execution").
- **Conflicting callback:** Two callbacks with different amounts for same instruction → amount mismatch → reject, do not confirm.
- **Ambiguous result:** Provider returns timeout/error → status FAILED with bounded retry; after max attempts, manual investigation required — never auto-success.
- **Service-role misuse:** Any RPC that writes confirmation columns must be `service_role`-only; `auth.role()` check inside RPC (pattern from `confirm_settlement_via_webhook()`).

---

## 8. Provider Readiness Matrix

| Provider | Adapter exists | Refund method | Production contract | Endpoint/docs | isProductionReady | Classification |
|---|---|---|---|---|---|---|
| M-Pesa | `mpesa.adapter.ts` (mock) | **None** — only initiate/query/webhook | Portal unavailable per LA decision | None verified | false | BLOCKED |
| e-Mola | `emola.adapter.ts` (mock) | **None** | Not verified | Not verified | false | MISSING |
| mKesh | `mkesh.adapter.ts` (mock) | **None** | Not verified | Not verified | false | MISSING |
| Bank transfer | No adapter | **None** | N/A — no API assumed | N/A | N/A | MISSING |
| Cards / PSP | No adapter in provider-interface registry | **None** | PSP dependencies unknown | N/A | N/A | MISSING |
| Sandbox | `sandbox-adapter.ts` | `processRefund()` exists (in-memory) | N/A | N/A | false | PARTIAL (test only) |

No provider has a production-ready refund endpoint. M-Pesa developer portal is explicitly unavailable — no endpoints, schemas, or callback contracts may be invented.

---

## 9. Recommended Implementation Stages

### Stage 1 — Durable outbound instruction store (no provider calls)
**Goal:** Persist submission intent and enable retry-safe preparation.
- Migration: `refund_outbound_instructions` table + RLS + grants + audit trigger.
- RPC: `prepare_refund_instruction()` (authenticated, ADMIN/SUPER_ADMIN via RBAC) — moves AUTHORIZED→AWAITING_EXTERNAL_CONFIRMATION, generates `instruction_reference`, idempotent.
- API: `POST /api/refunds/[id]/prepare` with `refund_submit` RBAC.
- Acceptance: Authorized refund can be prepared; instruction reference is deterministic and unique; replay returns same instruction; no provider call; no funds moved.

### Stage 2 — Service-role submission + provider adapter wiring
**Goal:** Submit to provider safely; record provider reference; bounded retries.
- RPC: `submit_refund_execution()` (service_role) — calls provider `processRefund()`, writes `provider_reference`, moves SUBMITTED→ACCEPTED/FAILED, attempts/next_attempt_at.
- Worker pattern: claim/complete using existing `provider_webhook_events`-style pattern (or new outbound claim RPC).
- Acceptance: Submission persists across retries; duplicate prevention via `(provider, provider_reference)`; max_attempts enforced; no client can trigger submission.

### Stage 3 — Authenticated refund webhook confirmation
**Goal:** Authoritative external confirmation binds to authorized refund.
- Route: `/api/webhooks/refunds` — HMAC verification, timestamp freshness, durable ingest/claim/complete cycle (copy settlement webhook pattern).
- RPC: `confirm_refund_via_webhook()` (service_role) — validates amount/currency/recipient against `refund_instructions`; sets `external_confirmation_status='CONFIRMED'` + `confirmed_at`; idempotent; failure paths never regress confirmed state.
- Acceptance: Only service_role + valid HMAC can confirm; amount/currency/recipient mismatch rejected; duplicate callbacks idempotent; `settlementCompleted`-style `refundCompleted` event emitted.

### Stage 4 — Ledger promotion + financial completion
**Goal:** Refund financially completed only after external confirmation.
- Inside `confirm_refund_via_webhook()`: create PENDING ledger entries at submission (or at confirmation), promote to ALIGNED on confirmation; double-entry balance assertion; escrow/payment-intent updates if required.
- Acceptance: Ledger balanced after confirmation; `refund_instructions.status='CONFIRMED'` only with external evidence; audit trail complete.

### Stage 5 — Provider-specific adapters (M-Pesa / e-Mola / mKesh / Bank / Cards)
**Goal:** Connect to real providers once contracts available.
- **Blocked** until M-Pesa portal available and e-Mola/mKesh contracts verified.
- Acceptance per provider: adapter implements `processRefund()` returning provider reference; webhook parser maps provider callback to standard status; `isProductionReady` only true after LA reviews contract.

---

## 10. LA Decisions Required

| Decision | Options | Recommendation |
|---|---|---|
| **D1: Confirmation column write path** | (a) New `confirm_refund_via_webhook()` RPC; (b) Extend `authorize_refund_request()` | **(a)** — keeps authorization and confirmation strictly separated, matching settlement pattern |
| **D2: Ledger entries at submission vs. confirmation** | (a) PENDING at submission, ALIGNED at confirmation (settlement pattern); (b) ALIGNED only at confirmation | **(a)** — provides durable pending record for retry/recovery; matches established settlement model |
| **D3: Outbound table schema** | (a) Dedicated `refund_outbound_instructions`; (b) Reuse `provider_webhook_events` | **(a)** — outbound instructions are a different lifecycle from inbound events (085 rationale explicitly separates them) |
| **D4: Partial refund accounting** | (a) Reverse platform fee proportionally; (b) No fee reversal on partial refund | **Defer to LA** — requires accounting sign-off |
| **D5: Provider contract verification** | (a) Wait for M-Pesa portal + e-Mola/mKesh docs; (b) Proceed with sandbox only | **(a)** — no provider-specific refund endpoints may be invented per LA decision |
| **D6: MODERATOR refund read** | (a) Allow MODERATOR read via `refund_read`; (b) Keep MODERATOR absent | **(b)** — maintain current stance; MODERATOR investigates only, no financial reads |

### Classification summary

| Area | Classification |
|---|---|
| Refund authorization (stages 1–2) | VERIFIED |
| Refund instruction preparation (stage 3) | MISSING |
| Outbound submission (stage 4) | MISSING |
| Provider acceptance (stage 5) | MISSING / BLOCKED (no provider contracts) |
| External confirmation (stage 6) | MISSING |
| Financial completion / ledger (stage 7) | MISSING |
| Webhook ingestion for refunds | MISSING |
| Provider readiness (M-Pesa/e-Mola/mKesh/Bank/Cards) | BLOCKED / MISSING |
| Security findings S1–S9 | VERIFIED |

---

**No implementation has been performed.** This report is strictly read-only discovery. Awaiting explicit LA authorization before any file edits, migrations, or database changes.

Git branch: `main` | HEAD: `37a755f313648ed28bd72b75e9de85b594c10dd6` | Working tree unchanged except pre-existing I-7.4.1 artifacts (untracked, preserved).

# I-7 Remaining-Scope Assessment

- Status: **Read-only assessment — I-7 is NOT complete**
- Date: 2026-12-08
- Environment: development repository only (`G:\NexCargo\nexcargov2`); development Supabase project only
- Baseline commit: `430aebaf516aef033f21652790acb4008ce83f91`
- Commits, pushes, deployments, migrations, credential changes or destructive Git operations performed: **none**
- Deliverable: this report only. No implementation is contained in this document.

---

## 1. Document Control and Authority

| Item | Value |
|---|---|
| Purpose | Consolidate the remaining I-7 scope after Workstream 1 (financial integrity) and Workstream 2 (accounting), and give an actionable completion sequence |
| Authority | ESS-001F (financial integration architecture), ESS-001D (webhook governance), ESS-001C (retry/failure policy), MOD-005 (escrow), MOD-013 (settlement and reconciliation), MOD-015 (disputes), PROMPT 0 v1.3 (authority boundaries) |
| Supersedes | Nothing. It supplements `i7-consolidated-completion-assessment.md` (2026-12-03, pre-W1/W2) and the accepted W1/W2 completion reports |
| Baseline preserved | HEAD `430aebaf516aef033f21652790acb4008ce83f91`; `origin/main...HEAD = 0 2`; no content diff (`git diff --stat` empty); 62 stat-only entries and 7 unrelated untracked artifacts untouched |
| Development database | Supabase project `cvdggspiudmudbbdkjrc`; introspection only (read-only SQL) |
| Prohibited in this pass | Schema changes, RLS changes, financial RPC changes, data mutation, provider calls, credential rotation, commits, pushes, deployments |

This assessment does not reopen accepted W1/W2 decisions. It does not treat adapters, schemas, migrations, RLS policies, or sandbox tests as evidence that a provider integration works. The distinction between **technical functionality** (code and database behaviour) and **operational readiness** (contracts, credentials, live execution, reconciliation with external records, and staffing) is maintained throughout.

---

## 2. Scope, Constraints, and Method

### 2.1 In scope

- All six payment channels named by ESS-001F: M-Pesa, e-Mola, mKesh, bank transfer, Visa, Mastercard.
- Payment initiation, provider execution, finality, and escrow funding.
- Bank escrow coordination and bank-of-record behaviour.
- Settlement types and execution, platform commission/fee handling.
- Refunds, disputes, chargebacks, and post-settlement recovery.
- Reconciliation and financial operations, including scheduled jobs and alerting.
- Financial security: webhook authenticity, idempotency, authority boundaries, immutability, audit.

### 2.2 Out of scope

- Implementing fixes.
- Re-deciding W1/W2 design decisions.
- Real provider onboarding.
- Clean-database replay (not authorised under read-only constraints).
- Production configuration changes.

### 2.3 Method

1. Read the accepted W1/W2 reports and the prior consolidated assessment.
2. Traced the active runtime path in `web/src` (not the dormant module adapters).
3. Inspected the migrations applied to the development database and the function ACLs, grants, RLS, triggers, and cron jobs.
4. Queried the development database read-only for applied migrations, financial function signatures, row counts, and seeded data.
5. Compared the resulting implementation against ESS-001F, ESS-001D, and the MOD anchors.
6. Classified every finding as **COMPLETE**, **PARTIAL**, **BLOCKED EXTERNAL**, **MISSING**, or **UNVERIFIED**.

### 2.4 Classification definitions

| Classification | Meaning |
|---|---|
| COMPLETE | Requirement is implemented and verified on the layers that can be verified without external provider execution |
| PARTIAL | A meaningful part exists and behaves correctly, but a required component, path, or verification is absent |
| BLOCKED EXTERNAL | Progress requires a provider/bank contract, credential, sandbox, or written operating rule that is not available |
| MISSING | No implementation exists |
| UNVERIFIED | Implementation may exist, but there is no reliable evidence (for example clean replay, live provider behaviour, or externally issued statement) |

---

## 3. Baseline and Evidence Inventory

### 3.1 Repository

- HEAD is `430aebaf516aef033f21652790acb4008ce83f91`; the branch is two commits ahead of `origin/main`, not pushed.
- `git diff --stat` is empty. The 62 working-tree entries are stat/mode-only; content is identical to the checkpoint. The 7 untracked artifacts are preserved.
- Accepted W1/W2 reports exist and describe the application and development-database layers as substantially complete, with external provider execution explicitly deferred.

### 3.2 Development database

- `supabase_migrations.schema_migrations` contains 90 applied versions; the latest is `103_i7_ws2_overfunding_detection`.
- W1/W2 migrations `094` through `103` are applied. Migration sources `082` through `103` are present on disk.
- Financial tables and functions exist with RLS enabled and client access restricted to `SELECT` on the governed tables.
- Financial row counts at assessment time:

| Table | Rows |
|---|---:|
| `financial_schema.financial_ledger_entries` | 6 |
| `financial_schema.payment_intents` | 3 |
| `financial_schema.settlement_requests` | 2 |
| `financial_schema.refund_instructions` | 0 |
| `financial_schema.refund_outbound_instructions` | 0 |
| `financial_schema.chargeback_cases` | 0 |
| `financial_schema.recovery_obligations` | 0 |
| `financial_schema.recovery_receipts` | 0 |
| `financial_schema.provider_webhook_events` | 0 |

- The seeded data is not acceptance evidence. All three payment intents are labelled `MPESA` with references such as `mpesa-live-tx-001`, `mpesa-callback-tx-live`, and `mpesa-e2e-live-tx-001`; the one confirmed escrow is `ESCROW_CLOSED`; one settlement is `EXECUTED` with reference `bank-settle-live-tx-001`. There are **zero durable webhook events**, so this data was not produced through the current callback boundary. It is legacy/seed data, not proof of a live integration.

### 3.3 Job scheduler

Only two `cron.job` entries exist, both for notifications:

| Job | Schedule | Command | Active |
|---|---|---|---|
| 1 | `* * * * *` | `communication_schema.drain_notification_queue(25)` | yes |
| 2 | `*/5 * * * *` | `communication_schema.recover_stalled_processing(300)` | yes |

No financial reconciliation, settlement submission, refund submission, chargeback aging, or recovery collection job exists.

---

## 4. Executive Verdict

**I-7 is not complete, and it cannot be completed by application work alone.**

- The internal financial core is strong: double-entry mirror ledger, append-only controls, settlement and refund state machines, W2 accounting (commission reversal, recovery obligations, chargeback lifecycle), RLS, service-role separation, and canonical reconciliation references are implemented and verified in the development environment.
- The external financial edge is not implemented: no production provider adapter, no outbound settlement or refund transmission, no bank escrow API, no card processor, no scheduled reconciliation against external records, and no operational worker fleet.
- The active payment path is deliberately sandbox-only. `LIVE_PROVIDER_EXECUTION_AUTHORIZED = false` in `web/src/infrastructure/payment-providers/provider-config.ts`, every production adapter throws, and `SandboxPaymentProvider` is used for all six methods.
- Configuration is not activation-ready. The repository's local environment defines M-Pesa variables that do not match the names the provider-config module reads, defines no e-Mola/mKesh/card/bank credentials, and defines no `WEBHOOK_SECRET`. `.env.production` contains only Supabase settings.
- The dormant MOD-011 mobile-money contracts are placeholders. The M-Pesa contract points at the Safaricom **Kenya** sandbox, and the e-Mola/mKesh endpoint paths are explicitly marked `[PLACEHOLDER — awaiting ... documentation]`.

**Verdict by layer**

| Layer | Verdict |
|---|---|
| Internal payment/settlement/refund/chargeback accounting | **Substantially complete and verified** |
| Provider execution and bank execution | **Not implemented; blocked external** |
| Operational readiness (jobs, alerts, operator surfaces, runbooks) | **Largely missing** |
| Production acceptance | **Not achievable yet** |

---

## 5. Payment Readiness Matrix

Visa and Mastercard share one `CARD` channel in code, so their rows are identical but are listed separately as required.

| Method | Active initiation | Finality path | Provider contract | Credentials / config | Classification | Principal blocker |
|---|---|---|---|---|---|---|
| **M-Pesa** | Sandbox adapter only (`/api/payments/initiate` → `PaymentInitiationService` → `SandboxPaymentProvider`) | Generic `/api/webhooks/payment` → `confirm_payment_via_webhook`; correct internally, never exercised by a real callback | MOD-011 contract is a placeholder pointing at `sandbox.safaricom.co.ke/mpesa` (Kenya), not Vodacom Mozambique | `.env.local` has `MPESA_API_KEY`, `MPESA_API_SECRET`, `MPESA_PASSKEY`; `provider-config` reads `MPESA_PUBLIC_KEY` and `MPESA_SERVICE_PROVIDER_CODE` — mismatch; no portal access | **BLOCKED EXTERNAL** (internal path PARTIAL) | Vodacom Mozambique contract, portal, credentials, callback registration |
| **e-Mola** | Sandbox adapter only | Generic payment webhook; not exercised | `E_MOLA_CONTRACT` has empty base URL and placeholder endpoints | No e-Mola variables in either env file | **BLOCKED EXTERNAL** | Movitel API documentation, contract, credentials |
| **mKesh** | Sandbox adapter only | Generic payment webhook; not exercised | `MKESH_CONTRACT` has empty base URL and placeholder endpoints | No mKesh variables in either env file | **BLOCKED EXTERNAL** | Tmcel API documentation, contract, credentials |
| **Bank transfer** | Sandbox adapter only; no bank integration | Generic payment webhook only; no bank-statement matching or bank-originated confirmation | No bank adapter and no bank integration contract | Only `BANK_TRANSFER_API_KEY` is declared as an expected name; not present | **MISSING** (coordination), **BLOCKED EXTERNAL** (bank contract) | Bank partner/API, escrow account operating procedure, statement format |
| **Visa** | Sandbox `CARD` adapter only | Generic payment webhook; no card-network/acquirer callback | No card processor contract, no 3-D Secure, no tokenisation | `CARD_API_KEY`/`CARD_API_SECRET` declared but absent | **MISSING** (card acquiring), **BLOCKED EXTERNAL** | Acquirer/PSP contract, PCI scope, 3-D Secure, webhook specification |
| **Mastercard** | Same as Visa (`CARD`) | Same as Visa | Same as Visa | Same as Visa | **MISSING** (card acquiring), **BLOCKED EXTERNAL** | Same as Visa |

`PAYPAL` also appears in the initiation route and registry but is outside the six-channel scope; it is likewise sandbox-only and has no live configuration.

**Readiness interpretation:** none of the six methods is ready to move real money. Internal state handling exists; channel execution and channel-specific evidence do not.

---

## 6. Standard Payment Initiation and Provider Boundary

### 6.1 Active path (verified)

- `POST /api/payments/initiate` accepts `MPESA`, `MKESH`, `EMOLA`, `CARD`, `PAYPAL`, `BANK_TRANSFER`.
- `PaymentInitiationService` reads the escrow under RLS, derives amount and currency from the escrow (never from the client), calls `initiate_payment_intent`, then invokes the registered adapter.
- The provider registry maps every method to `SandboxPaymentProvider`. `MPesaProviderAdapter`, `EMolaProviderAdapter`, `MKeshProviderAdapter`, `CardProcessorProviderAdapter`, and `BankTransferProviderAdapter` all have `isProductionReady = false` and throw from every operation except signature verification, which returns `false`.
- `provider-config.ts` hard-disables live execution and only reports credential *presence*; it never returns secret values.
- The sandbox adapter is an in-memory deterministic stub. It makes no network call.

### 6.2 Dormant MOD-011 adapters

The MOD-011 mobile-money adapters and gateway are mock/sandbox implementations with simulated tokens and no network calls. They are **not** wired into `PaymentInitiationService`. They therefore do not constitute a provider integration and cannot be used as acceptance evidence.

### 6.3 Timeout and ambiguity handling

`PaymentInitiationService` treats a timeout or ambiguous provider outcome conservatively and does not assume success. This is correct. However, because the only active adapter is the sandbox, this behaviour has not been exercised against a real timeout, a duplicate provider reference, or a late callback.

---

## 7. Payment Finality and Webhook Governance

### 7.1 What is correct

- `/api/webhooks/payment` verifies a mandatory HMAC-SHA256 signature, fails closed when the secret is absent, writes to a durable provider event store, and only then calls `public.confirm_payment_via_webhook`.
- `confirm_payment_via_webhook`, `confirm_refund_via_webhook`, and `confirm_settlement_via_webhook` are `service_role`-only in the database. Provider confirmation is the sole path to financial finality.
- Refund and settlement webhooks validate instruction identity, provider reference, amount, currency, and recipient before applying.
- Idempotent replay is handled by the database functions and the durable event store.
- `/api/webhooks/mpesa` is intentionally disabled (HTTP 410), so there is no competing finality path.

### 7.2 What is not ready

1. **One global secret.** All payment, refund, and settlement callbacks use the same `WEBHOOK_SECRET`. ESS-001D requires source-authenticated provider callbacks; per-provider secrets, key identifiers, rotation, and provider-specific signature schemes are absent.
2. **Secret not configured.** `WEBHOOK_SECRET` appears in neither `.env.local` nor `.env.production`. In the checked-in configuration the callback boundary therefore rejects every callback. Deployment platforms may inject it separately, but that must be verified before any go-live.
3. **No per-provider source control.** There is no IP allowlist, mTLS, or provider key-id validation. A single shared secret is the entire trust boundary.
4. **Limited replay window.** Timestamp checking rejects only future skew beyond five minutes; stale-but-valid signed callbacks are accepted. The durable event store prevents duplicate effects, but it does not reject an old captured payload with a new effect key.
5. **No quarantine/DLQ workflow.** Invalid events are rejected, not quarantined for operator review as ESS-001D requires. There is no DLQ table, replay console, or aged-event report.
6. **No channel-specific finality evidence.** No real M-Pesa, e-Mola, mKesh, card, or bank callback has been processed. The development database contains zero `provider_webhook_events`, and the seeded `CONFIRMED` intents predate the current boundary.

### 7.3 Finality verdict

**PARTIAL.** The internal confirmation mechanism is sound; the external authenticity and operational evidence are not.

---

## 8. Bank Escrow Coordination

ESS-001F makes the regulated bank the sole custody and execution authority. The implementation has storage fields but no coordination mechanism.

| Requirement | Implementation | Evidence | Gap |
|---|---|---|---|
| Bank is the only execution authority | Design honoured: NexCargo never holds funds; the ledger is a mirror | Specs and code comments | No bank integration exists to exercise the principle |
| Escrow funding confirmed by the bank | `escrow_records.bank_confirmation_status` field exists | Column present; one seeded row is `CONFIRMED` | No bank-originated confirmation path; the value can only be set by data operations |
| Bank release/settlement instruction | `settlement_requests.bank_execution_reference` field exists | Column present; one seeded `EXECUTED` row has a reference | No outbound bank API call anywhere; `executeSettlement` is defined but never invoked by a service |
| Bank statement reconciliation | None | No bank statement model, parser, ingestion route, or job | Required by ESS-001F §8.1–8.2 |
| Escrow account operating procedure | Not represented | No runbook, account mapping, or bank-hold reference workflow | Required for operations |

**Classification: MISSING, BLOCKED EXTERNAL.** The data model anticipates bank coordination; the integration and operating procedure do not exist. `bank_confirmation_status` and `bank_execution_reference` are currently operator/data-entry fields, not bank-verified facts.

---

## 9. Settlement and Commission

### 9.1 Settlement request, approval, and instruction (internal)

- `POST /api/settlements` creates a request; `?execute=true` issues an instruction.
- `create_settlement_request` accepts `FULL` and `MILESTONE`, rejects `REFUND` (refunds use the dedicated workflow), derives the authoritative amount from the escrow, and enforces requester scope.
- `approve_settlement` and `execute_settlement` enforce financial roles and state/version checks.
- Settlement finality is separated from execution: `execute_settlement` produces an instruction and ledger entries, with `funds_moved=false`; `confirm_settlement_via_webhook` is the only path to external completion.
- The platform fee is derived server-side from `platform_fee_config` (current dev value 5.00% MZN); the transporter payout is the authoritative amount minus the fee; ledger fee and payout pairs are written atomically.
- W1 corrected the settlement reconciliation reference mismatch and the caller-scope defect; W2 added escrow availability and conservation checks.

### 9.2 Settlement types

| Type | Status |
|---|---|
| FULL | Implemented and enforced |
| MILESTONE | Implemented at the database level (partial release, repeated milestones allowed); no operational milestone policy, UI, or provider evidence |
| REFUND | Deliberately routed to the refund workflow rather than a settlement; this is consistent with W1/W2 and is not a gap |

### 9.3 Commission

Commission is deterministic, server-derived, non-client-editable, and now reversible proportionally on post-settlement refunds (W2). Cumulative reversal is capped at recognised commission, and the ledger treatment is balanced. This is **COMPLETE** internally.

### 9.4 External execution

No service calls `executeSettlement` on any provider. The sandbox implementation exists but is unused; production adapters throw. Settlement finality therefore depends on a callback that no real system can send. Provider-side settlement fees and bank deduction behaviour are unknown and were correctly not invented.

**Classification: COMPLETE (internal settlement and commission), BLOCKED EXTERNAL (execution and finality).**

---

## 10. Refunds, Disputes, and Chargebacks

### 10.1 Refunds

| Stage | Status |
|---|---|
| Request (`POST /api/refunds`) | COMPLETE — records a request only, no funds move |
| Authorize / reject | COMPLETE — role-enforced, rejection requires reason, idempotency on caller + key |
| Prepare (`POST /api/refunds/[id]/prepare`) | COMPLETE — creates a `PREPARED` outbound instruction, no provider call |
| Submit | **PARTIAL** — `RefundExecutionService.submit` exists and is `service_role`-only, but **no worker, queue, or route invokes it** |
| Confirm | COMPLETE internally — `/api/webhooks/refunds` → `confirm_refund_via_webhook`; amount, currency, recipient and reference validated |
| Accounting | COMPLETE — W2 funded/recovery split, proportional commission reversal, balanced ledger, conservation |
| External execution | **BLOCKED EXTERNAL** — no provider refund API call, no credentials, no contract |

The refund state machine is well-formed but cannot complete a real refund because the submission step has no runtime. This is the single most important internal gap in the refund flow.

### 10.2 Disputes

- `raise_dispute_hold` and `resolve_dispute_financial_outcome` exist; resolution is `ADMIN`/`SUPER_ADMIN` only; `MODERATOR` is denied at the database.
- W2 added explicit `SPLIT_SETTLEMENT` allocations that must reconcile to the held balance, plus distinct full/partial refund escrow effects.
- Dispute resolution creates obligations/decisions but moves no funds; a separate settlement or refund instruction is still required.
- There is no dispute UI and no operational queue; the API routes are the only surface.

**Classification: COMPLETE (authority and accounting semantics), PARTIAL (operational surface).**

### 10.3 Chargebacks

- `chargeback_cases` exists with `RECEIVED → UNDER_REVIEW → ACCEPTED/REJECTED → CLOSED`.
- `ingest_chargeback` and `decide_chargeback` exist; ingestion and recovery receipt recording are `service_role`-only; decisions are authenticated financial roles; open cases hold value; accepted cases write one balanced pair; replay is idempotent.
- There is **no HTTP route** for chargeback ingestion or decision, **no card-network adapter**, and **no operator UI**. The only caller would be an external trusted service that does not exist.
- There are zero chargeback rows; no provider has sent a chargeback.

**Classification: PARTIAL, BLOCKED EXTERNAL.** Schema and accounting are ready; ingestion, adjudication workflow, and network integration are not.

### 10.4 Recovery

- `recovery_obligations` and `recovery_receipts` exist; the recognition split is correct; over-recovery is rejected; receipts are `service_role`-only and balanced.
- There is no scheduler, no dunning/collection workflow, no receipt-capture API, and no UI.
- The W2 report explicitly records the recovery scheduler as "not activated" and the operator UI as absent.

**Classification: PARTIAL.**

---

## 11. Reconciliation, Workers, and Financial Operations

### 11.1 Reconciliation

- `GET /api/reconciliation/[escrowId]` delegates to `reconcileEscrow`, uses canonical `TXN-*` references, covers payment, settlement, refund, recovery, chargeback, and conservation checks, and distinguishes internal instruction from external confirmation.
- W1 fixed false mismatches; W2 added the WS2 records and `buildEscrowPosition`.
- Reconciliation is **on-demand only**. There is no daily batch, no real-time critical-transaction matcher, and no external statement ingestion. The code header explicitly records scheduled reconciliation as deferred.
- A mismatch is returned to the caller. It does not emit a `ReconciliationMismatchDetected` event, does not alert, and does not trigger the ESS-001F protective freeze. No consumer exists.

### 11.2 Workers and queues

| Worker | Status |
|---|---|
| Notification dispatch / stall recovery | COMPLETE (two cron jobs) |
| Payment callback processing | Inline in the route; no worker |
| Settlement submission to bank | MISSING |
| Refund submission to provider | MISSING |
| Chargeback ingestion/aging | MISSING |
| Recovery collection/reminder | MISSING |
| Reconciliation scheduling | MISSING |
| Financial DLQ / retry console | MISSING |

### 11.3 Operator surfaces

There are no admin/finance/operations pages in the application. Every `page.tsx` is shipper- or transporter-facing. Financial operations are reachable only through API routes and, for several actions, only through service-role RPCs.

**Classification: PARTIAL (on-demand reconciliation), MISSING (scheduled reconciliation, external ledger sync, workers, alerting, operator UI).**

---

## 12. Financial Security, Authority, and Audit

| Control | Result | Evidence |
|---|---|---|
| No-custody design | Sound | Specs and code; no provider/bank credential or custody path in the application |
| Live execution hard-disable | Sound | `LIVE_PROVIDER_EXECUTION_AUTHORIZED = false`; production adapters throw |
| Secret exposure prevention | Sound | Server-only config; no `NEXT_PUBLIC_*` provider secrets; presence-only reporting |
| RLS on financial tables | Present | All governed financial tables have RLS enabled; clients have `SELECT` only |
| Ledger immutability | Enforced | Trigger blocks update/delete; only `reconciliation_status` may change |
| Balanced transactions | Enforced | Deferred constraint trigger rejects unbalanced references |
| Service-role separation | Sound | Confirmation, chargeback ingestion, recovery receipts, position function, settlement caller-scope are correctly restricted |
| Role separation | Sound | `MODERATOR` excluded from financial decisions; `SUPER_ADMIN` retention for high-impact actions |
| Financial audit triggers | Present | Triggers on escrow, intents, settlements, fees, refunds, outbound instructions, ledger, chargebacks, recovery |
| Webhook authenticity | Weak for production | One global secret; no per-provider scheme; secret absent in repo env files |
| Idempotency | Sound | Database-level replay protection plus durable event store |
| Migration reproducibility | Source-level complete; clean replay unverified | Applied through 103; a destructive replay was not authorised |

**Classification: COMPLETE (authority, immutability, audit, data access), PARTIAL (callback authenticity).**

---

## 13. Findings Register

Each finding states requirement, implementation, evidence, gap, acceptance consequence, dependency, and proposed action.

### F-01 — Migration fidelity and applied state

- **Classification:** COMPLETE
- **Requirement:** Reproducible forward migrations; accepted W1 outcome.
- **Implementation:** 090 applied versions through `103_i7_ws2_overfunding_detection`; on-disk `082`–`103`.
- **Evidence:** `supabase_migrations.schema_migrations`; W1 report; W2 Final Acceptance Addendum section C.
- **Gap:** Clean empty-database replay was not executed under read-only authorization.
- **Acceptance consequence:** Dev end state is trustworthy; a fresh environment is not yet proven.
- **Dependency:** Authorization for a disposable database.
- **Action:** Run a clean replay in a disposable environment during implementation phase (work group A).

### F-02 — Payment intent creation and amount authority

- **Classification:** COMPLETE
- **Requirement:** MOD-005 §4.2; escrow-derived amount; RLS-scoped read.
- **Implementation:** `/api/payments/initiate`, `PaymentInitiationService`, `initiate_payment_intent`.
- **Evidence:** Service derives amount/currency from escrow; RPC is `authenticated`; state guard `PENDING_CREATION`/`FUNDS_INITIATED`.
- **Gap:** None internal.
- **Acceptance consequence:** Payment initiation is safe to expose in sandbox.
- **Dependency:** None.
- **Action:** Retain; add live provider tests in group B/C.

### F-03 — Provider adapters and live execution

- **Classification:** BLOCKED EXTERNAL
- **Requirement:** ESS-001F §4; six channels; provider is execution authority.
- **Implementation:** Sandbox adapter only; production stubs throw; MOD-011 adapters are mock and not wired.
- **Evidence:** `provider-registry.ts`, `provider-config.ts`, `payment-initiation-service.ts`.
- **Gap:** No production adapter, endpoint, credential, or contract for any channel.
- **Acceptance consequence:** No real payment can be initiated.
- **Dependency:** Provider/bank onboarding (group C) and verified contracts (group B).
- **Action:** Implement adapters against verified contracts; keep sandbox default until activation gate passes.

### F-04 — Provider credential and environment mapping

- **Classification:** MISSING
- **Requirement:** Server-only, per-provider credentials; fail safely.
- **Implementation:** `CREDENTIAL_ENV_KEYS` declares M-Pesa as `MPESA_API_KEY`, `MPESA_PUBLIC_KEY`, `MPESA_SERVICE_PROVIDER_CODE`; e-Mola/mKesh/card/bank keys declared but unset.
- **Evidence:** `.env.local` has `MPESA_API_KEY`, `MPESA_API_SECRET`, `MPESA_PASSKEY` (no `MPESA_PUBLIC_KEY` or `MPESA_SERVICE_PROVIDER_CODE`); `.env.production` has only Supabase keys and no `WEBHOOK_SECRET`.
- **Gap:** Credential names do not match; most providers have no credentials at all; production configuration is not present in the repository.
- **Acceptance consequence:** Even if live execution were authorised, configuration would fail or report credentials absent.
- **Dependency:** Actual credentials from group C.
- **Action:** Normalise the credential contract per provider, document it, and validate it at startup without logging values.

### F-05 — Webhook authenticity and per-provider governance

- **Classification:** PARTIAL
- **Requirement:** ESS-001D mandatory signature/timestamp/source validation, quarantine, DLQ.
- **Implementation:** Global HMAC-SHA256, fail-closed, durable event store, future-skew timestamp check.
- **Evidence:** `/api/webhooks/payment`, `/api/webhooks/refunds`, `/api/webhooks/settlement`; `WEBHOOK_SECRET` absent from both env files.
- **Gap:** No per-provider secrets/signature schemes; no IP/mTLS allowlist; no quarantine/DLQ; stale-callback window open.
- **Acceptance consequence:** A production callback cannot be trusted per provider; with the checked-in configuration it cannot be accepted at all.
- **Dependency:** Provider signature specifications (group B) and secret provisioning (group C/D).
- **Action:** Implement a per-provider verification registry, key rotation, source allowlist, and quarantine/DLQ with replay tooling.

### F-06 — Payment finality and escrow funding evidence

- **Classification:** PARTIAL
- **Requirement:** ESS-001F §3; bank/provider confirmation is the only finality.
- **Implementation:** `confirm_payment_via_webhook` service-role only; advances escrow and writes ledger.
- **Evidence:** Function ACL; three seeded `CONFIRMED` intents with zero `provider_webhook_events`.
- **Gap:** No real confirmation ever processed; seeded data is not evidence.
- **Acceptance consequence:** Finality is correct in design, unproven in operation.
- **Dependency:** F-03, F-05.
- **Action:** Capture provider sandbox callbacks end-to-end and retain signed event evidence.

### F-07 — Payment status inquiry

- **Classification:** PARTIAL
- **Requirement:** MOD-005 §4.2; accurate status.
- **Implementation:** `GET /api/payments/[id]/status` returns intent/escrow context.
- **Evidence:** Route reads internal state.
- **Gap:** No provider status poll (`queryPayment`) in the active path; status can lag a provider outage.
- **Acceptance consequence:** Operators rely on callbacks only.
- **Dependency:** Provider query API (group B).
- **Action:** Add a reconciliation poll for stale `FUNDS_INITIATED` intents.

### F-08 — Bank escrow coordination

- **Classification:** MISSING / BLOCKED EXTERNAL
- **Requirement:** ESS-001F §2.2, §3, §4.4, §6.
- **Implementation:** Fields `bank_confirmation_status` and `bank_execution_reference`; no bank integration.
- **Evidence:** No bank adapter, route, statement model, or job; registry has no bank implementation.
- **Gap:** No bank-originated confirmation, release instruction, or statement reconciliation.
- **Acceptance consequence:** Bank is not actually the execution authority in the running system; values are manually entered.
- **Dependency:** Bank partner, API, escrow account procedure (group C).
- **Action:** Define the bank integration contract and operating procedure; implement statement ingestion and release transmission.

### F-09 — Settlement request, approval, and instruction

- **Classification:** COMPLETE
- **Requirement:** MOD-013 §4.3, §5.5; W1.
- **Implementation:** `/api/settlements`, `SettlementExecutionService`, `create/approve/execute_settlement`.
- **Evidence:** Functions present with correct ACLs; caller scope repaired by 095; canonical references by W1/W2.
- **Gap:** None internal; external transmission is separate (F-10).
- **Acceptance consequence:** Settlement can be governed internally.
- **Dependency:** None.
- **Action:** Retain.

### F-10 — Settlement external execution and finality

- **Classification:** BLOCKED EXTERNAL / PARTIAL
- **Requirement:** ESS-001F §6.3; never execute without bank confirmation.
- **Implementation:** `execute_settlement` issues an instruction; `/api/webhooks/settlement` confirms; `executeSettlement` adapter method exists but is never called.
- **Evidence:** No call site for `executeSettlement`; production adapters throw; zero real settlement callbacks.
- **Gap:** No outbound bank transmission.
- **Acceptance consequence:** A settlement can reach `APPROVED` but cannot be executed against a bank by NexCargo.
- **Dependency:** F-08.
- **Action:** Implement the bank submission worker and confirmation reconciliation.

### F-11 — Platform commission and fee handling

- **Classification:** COMPLETE (internal) / BLOCKED EXTERNAL (provider-side fees)
- **Requirement:** MOD-013; ESS-001F §6.
- **Implementation:** Server-derived fee from `platform_fee_config`; fee and payout ledger pairs; W2 commission reversal.
- **Evidence:** Current dev fee 5.00% MZN; 088/096/098 logic; W2 probes.
- **Gap:** Provider processing-fee deduction behaviour unknown.
- **Acceptance consequence:** Internal commission is correct; net external payout may differ.
- **Dependency:** Provider fee schedules (group B).
- **Action:** Add a provider-fee reconciliation line once schedules are verified.

### F-12 — Settlement types and milestone policy

- **Classification:** PARTIAL
- **Requirement:** ESS-001F §6.2 (FULL, MILESTONE, REFUND).
- **Implementation:** `FULL` and `MILESTONE` supported; `REFUND` intentionally routed to refunds.
- **Evidence:** Migration 088/089/095 type checks and partial-release logic.
- **Gap:** No milestone definition, trigger policy, UI, or operational evidence.
- **Acceptance consequence:** Milestones are technically possible but not governable.
- **Dependency:** Product/LA milestone policy.
- **Action:** Define milestone events and authorization; add tests for repeated partial releases.

### F-13 — Refund request, authorization, rejection

- **Classification:** COMPLETE
- **Requirement:** I-7.4.1; MOD-013 §4.6.
- **Implementation:** `/api/refunds`, `/[id]/authorize`, `/[id]/reject`; three SECDEF RPCs.
- **Evidence:** RLS excludes `MODERATOR`; idempotency and reason enforcement.
- **Gap:** None internal.
- **Acceptance consequence:** Refund governance is sound.
- **Dependency:** None.
- **Action:** Retain.

### F-14 — Refund preparation, submission, and confirmation

- **Classification:** PARTIAL
- **Requirement:** I-7.4.2; provider executes, webhook confirms.
- **Implementation:** Prepare route and `RefundExecutionService.submit`; webhook confirmation RPC.
- **Evidence:** `prepare` route exists; `submit` has no route/worker caller; refunds table has zero rows.
- **Gap:** No runtime submits the prepared instruction to a provider; no external refund can occur.
- **Acceptance consequence:** Refunds stall at `PREPARED` in any real workflow.
- **Dependency:** F-03 and a trusted worker (group A).
- **Action:** Build the refund submission worker with provider adapter, retry, and ambiguous-outcome handling.

### F-15 — Refund accounting

- **Classification:** COMPLETE
- **Requirement:** W2 D1–D8; MOD-013 §4.4.
- **Implementation:** Funded/recovery split, proportional commission reversal, balanced ledger, conservation.
- **Evidence:** W2 probes B, F; reconciliation-service; migrations 098/102.
- **Gap:** None internal.
- **Acceptance consequence:** Accounting is auditable.
- **Dependency:** None.
- **Action:** Retain.

### F-16 — Dispute hold and financial outcome

- **Classification:** COMPLETE (authority) / PARTIAL (operations)
- **Requirement:** MOD-005 §4.4; MOD-015.
- **Implementation:** `raise_dispute_hold`, `resolve_dispute_financial_outcome`, explicit split allocations.
- **Evidence:** 086/099; MODERATOR denied; allocation reconciliation enforced.
- **Gap:** No UI or operational queue; decisions still need a downstream financial instruction.
- **Acceptance consequence:** Correct but manual.
- **Dependency:** Operator surface (group A).
- **Action:** Add an admin dispute console and case queue.

### F-17 — Chargeback lifecycle

- **Classification:** PARTIAL / BLOCKED EXTERNAL
- **Requirement:** W2 D5; card-network chargeback handling.
- **Implementation:** `chargeback_cases`, `ingest_chargeback`, `decide_chargeback`, hold and balanced-pair accounting.
- **Evidence:** ACLs; zero rows; no HTTP route or card adapter.
- **Gap:** No ingestion channel, adjudication UI, or network integration.
- **Acceptance consequence:** Chargebacks cannot enter the system in production.
- **Dependency:** Acquirer/network contract (group B/C).
- **Action:** Add a signed chargeback intake, operator console, and evidence workflow.

### F-18 — Recovery obligations and receipts

- **Classification:** PARTIAL
- **Requirement:** W2 D6; post-settlement recovery.
- **Implementation:** Obligations, receipts, over-recovery guard, balanced ledger.
- **Evidence:** W2 probes F; zero rows; service-role only.
- **Gap:** No scheduler, dunning, receipt-capture route, or UI.
- **Acceptance consequence:** Recovery is recorded but never pursued.
- **Dependency:** Collections policy (LA) and operator tooling (group A/D).
- **Action:** Build a recovery queue, reminder schedule, and evidenced receipt intake.

### F-19 — On-demand reconciliation

- **Classification:** COMPLETE
- **Requirement:** MOD-013 §6.3; MOD-005 §7.6.
- **Implementation:** `/api/reconciliation/[escrowId]`, `reconcileEscrow`, `buildEscrowPosition`.
- **Evidence:** W2 canonical references and WS2 record coverage; participant scoping.
- **Gap:** None internal.
- **Acceptance consequence:** Escrow-level reconciliation is trustworthy.
- **Dependency:** None.
- **Action:** Retain.

### F-20 — Scheduled reconciliation and external-ledger synchronisation

- **Classification:** MISSING
- **Requirement:** ESS-001F §8.1–8.2; §2.4, §7.1.
- **Implementation:** None.
- **Evidence:** Only two notification cron jobs; no statement model or sync.
- **Gap:** No daily batch, no real-time matcher, no bank/provider statement ingestion.
- **Acceptance consequence:** Internal records can drift from external records undetected.
- **Dependency:** Bank/provider statement formats (group B).
- **Action:** Add a reconciliation job, statement ingestion, exception ledger, and alerting.

### F-21 — Financial workers and retry infrastructure

- **Classification:** MISSING
- **Requirement:** ESS-001C retry policy; ESS-001D DLQ.
- **Implementation:** No financial worker or queue.
- **Evidence:** No scheduler entries; no outbox; refund submit has no caller.
- **Gap:** No settlement/refund/chargeback/recovery processing, retry, or DLQ.
- **Acceptance consequence:** Financial flows cannot progress autonomously or recover from transient failures.
- **Dependency:** Infrastructure/ops decision (group D).
- **Action:** Introduce an outbox/worker model with bounded retries, idempotency, and a DLQ.

### F-22 — Reconciliation alerting, escalation, and protective freeze

- **Classification:** PARTIAL
- **Requirement:** ESS-001F §8.3.
- **Implementation:** Mismatches are computed and returned.
- **Evidence:** Reconciliation service and route; notification handler supports only booking/payment/settlement templates.
- **Gap:** No `ReconciliationMismatchDetected` event, alert, escalation, or settlement freeze.
- **Acceptance consequence:** A mismatch is visible only to a caller who asks.
- **Dependency:** Event registry and operations (group A).
- **Action:** Emit mismatch events, alert operations, and implement the protective freeze with a separate resumption permission.

### F-23 — Operator and administrative surfaces

- **Classification:** MISSING
- **Requirement:** Operational usability for finance, disputes, chargebacks, recovery.
- **Implementation:** API routes only; no admin/finance pages.
- **Evidence:** All existing pages are shipper/transporter-facing.
- **Gap:** Operators cannot review queues, evidence, or exceptions in the product.
- **Acceptance consequence:** Operations depend on direct API/SQL access.
- **Dependency:** Product design.
- **Action:** Build the finance operations console with RBAC-aligned views.

### F-24 — Production configuration and secrets

- **Classification:** MISSING / UNVERIFIED
- **Requirement:** Deployment-time provider and webhook configuration.
- **Implementation:** Repository env files define no provider credentials beyond partial M-Pesa names and no `WEBHOOK_SECRET`.
- **Evidence:** `.env.local`, `.env.production` key inventories.
- **Gap:** The deployment platform may inject values, but this is unverified; the names still do not match the code contract.
- **Acceptance consequence:** Production cannot authenticate callbacks or call providers from the checked-in configuration.
- **Dependency:** Group C/D.
- **Action:** Define a deployment configuration contract, provision secrets in the platform, and add a non-secret startup readiness report.

### F-25 — Automated test coverage

- **Classification:** PARTIAL
- **Requirement:** Business-logic and regression protection.
- **Implementation:** Unit, migration-guard, and WS1/WS2 tests exist.
- **Evidence:** I-7 test files for provider foundation, refund authority/execution, dispute authority, release finality, WS1, WS2.
- **Gap:** No provider contract tests, no E2E with a real sandbox, no scheduled reconciliation or worker tests.
- **Acceptance consequence:** Internal logic is protected; integration regressions are not.
- **Dependency:** Group B/C.
- **Action:** Add contract tests and a sandbox E2E harness.

### F-26 — Escrow Intervention Request (EIR)

- **Classification:** MISSING / scope decision required
- **Requirement:** ESS-001F §15.6–§15.10.
- **Implementation:** None.
- **Evidence:** No table, route, or service.
- **Gap:** The governed intervention object defined by the specification is not implemented.
- **Acceptance consequence:** If I-7 is judged to include EIR, acceptance fails; if not, it must be explicitly deferred.
- **Dependency:** LA scope decision.
- **Action:** Obtain an explicit inclusion/deferral decision before closing I-7.

### F-27 — Clean-room replay

- **Classification:** UNVERIFIED
- **Requirement:** Migration reproducibility.
- **Implementation:** Source corrected and forward-applied.
- **Evidence:** W2 Addendum C records readiness but no replay.
- **Gap:** A fresh database has not been built from source.
- **Acceptance consequence:** Environment portability is assumed, not proven.
- **Dependency:** Disposable database authorization.
- **Action:** Execute in group A.

---

## 14. Work Grouping and Completion Sequence

### Group A — Can proceed now (internal, no external contract required)

1. **A1 Refund submission runtime.** Add a trusted submission worker or service path that calls `RefundExecutionService.submit`, with sandbox adapter support, bounded retries, idempotency, and ambiguous-outcome handling.
2. **A2 Financial worker/outbox foundation.** Introduce durable outbox, worker entry point, DLQ, and replay tooling reusable by settlement, refund, chargeback, and recovery.
3. **A3 Scheduled reconciliation.** Add a reconciliation cron/job, exception storage, mismatch event emission, and operator alerting; keep the protective freeze gated behind the correct permission.
4. **A4 Operator surfaces.** Build finance/dispute/chargeback/recovery queues over the existing RPCs, with RBAC-aligned read and action controls.
5. **A5 Webhook hardening.** Per-provider verification registry, secret rotation design, source allowlists, stale-timestamp policy, and quarantine/DLQ.
6. **A6 Configuration contract.** Normalise credential names, add a non-secret readiness report, and align the M-Pesa variable set with the code.
7. **A7 Chargeback/recovery intake APIs.** Expose service-role-only intake to a trusted internal caller and add operator decision endpoints.
8. **A8 Sandbox E2E harness.** Exercise initiation → callback → escrow lock → settlement → refund → chargeback → recovery entirely in sandbox.
9. **A9 Clean-room migration replay.** Replay into a disposable database and compare the applied set and protected hashes.
10. **A10 Runbooks and evidence templates.** Incident, mismatch, chargeback, recovery, and provider-outage procedures.

### Group B — Requires verified external documentation

1. M-Pesa (Vodacom Mozambique) API contract, OAuth/signature scheme, error codes, callback format, sandbox access.
2. e-Mola API contract, authentication, callback format, error codes.
3. mKesh API contract, authentication, callback format, error codes.
4. Bank escrow API/statement format, release instruction schema, hold/release semantics, cut-off times.
5. Card acquirer/PSP contract: authorisation, capture, refund, chargeback reason codes, 3-D Secure, tokenisation, PCI scope.
6. Provider fee schedules and deduction behaviour.
7. Chargeback liability and evidence rules.
8. Provider status-query and retry semantics.

### Group C — External onboarding and commercial dependencies

1. Provider merchant accounts, KYC, and contracts.
2. Bank escrow account and operating agreement.
3. Card acquirer/PSP onboarding and PCI assessment.
4. Sandbox and production credentials, IP allowlists, webhook registrations.
5. Legal/compliance sign-off for refunds, chargebacks, and recovery.

### Group D — Operational activation

1. Production secret provisioning and rotation.
2. Monitoring, alerting, on-call, and escalation.
3. Reconciliation run schedule and ownership.
4. Pilot with a low-value, capped channel.
5. Go-live approval, rollback plan, and cutover.
6. Post-launch reconciliation and incident review.

### Recommended sequence

| Phase | Content | Exit gate |
|---|---|---|
| 0 | Confirm F-26 EIR scope; freeze provider selection | LA decision recorded |
| 1 | Group A1–A10 | Internal readiness suite green; sandbox E2E passes; replay passes |
| 2 | Group B verification | Every selected channel has a verified contract and signed test evidence |
| 3 | Group C onboarding | Credentials, accounts, and callback registrations issued |
| 4 | Adapter implementation and contract tests | Provider sandbox E2E passes per channel |
| 5 | Group D activation | Monitoring, runbooks, pilot, rollback proven |
| 6 | Production acceptance | External reconciliation matches; exit criteria met |

Do not start phase 4 before phase 2 is complete. Do not start phase 5 before phase 4 evidence is retained.

---

## 15. Acceptance Criteria, Verification, Residual Risks, and Decisions Required

### 15.1 Development acceptance (achievable now)

- [ ] Group A work merged with tests.
- [ ] Sandbox E2E covers all six methods and all financial instruments.
- [ ] Refund submission reaches provider confirmation in sandbox.
- [ ] Scheduled reconciliation runs, stores exceptions, and alerts.
- [ ] Mismatch event and protective freeze behave as specified.
- [ ] Chargeback and recovery intake/decision paths exercised with evidence.
- [ ] Clean-room migration replay matches the applied set and protected hashes.
- [ ] No regression in W1/W2 invariants or protected function hashes.

### 15.2 Production acceptance (blocked until external dependencies resolve)

- [ ] A real payment per channel is initiated, confirmed by a signed provider callback, and reconciled.
- [ ] A real bank settlement release is executed and matched to a bank statement.
- [ ] A real refund is submitted, confirmed, and accounted.
- [ ] A real chargeback is ingested and adjudicated.
- [ ] A real recovery obligation is collected and receipted.
- [ ] Daily reconciliation matches external records with zero unexplained differences.
- [ ] Monitoring, alerting, on-call, and rollback are demonstrated.
- [ ] Secrets are provisioned and rotated; no secret is exposed in client code or logs.

### 15.3 Residual risks

| Risk | Impact | Mitigation |
|---|---|---|
| Sandbox-only path mistaken for integration | False go-live confidence | Keep `LIVE_PROVIDER_EXECUTION_AUTHORIZED = false`; require signed evidence per channel |
| Single global webhook secret | Cross-provider compromise | Per-provider verification, rotation, source allowlists |
| No outbound settlement/refund submission | Funds never move | Group A worker plus bank/provider contracts |
| No scheduled reconciliation | Undetected drift | Group A3 plus statement ingestion |
| Seeded "live" references | Misleading evidence | Quarantine or relabel dev data; never use it for acceptance |
| Credential-name mismatch | Silent configuration failure | Group A6 startup readiness report |
| No operator UI | Operational error and delay | Group A4 |
| Missing EIR decision | Scope ambiguity at closure | F-26 LA decision |
| Provider fee/chargeback policy unknown | Accounting differences | Group B verification before activation |

### 15.4 Decisions required from LA/HAO

1. **EIR scope:** is ESS-001F §15 EIR part of I-7 closure, or explicitly deferred?
2. **Provider selection and sequencing:** which of the six channels is first, and which are conditional?
3. **Bank partner and escrow operating model:** who confirms funding and releases, and through what interface?
4. **Card acquiring model:** direct acquirer, PSP, or both; what is the PCI scope?
5. **Provider fee policy:** how are provider deductions represented, and who bears them?
6. **Chargeback liability:** who funds an accepted chargeback when the escrow is already settled?
7. **Recovery policy:** dunning cadence, write-off threshold, and authority.
8. **PayPal:** in or out of the six-channel closure?
9. **Production activation gate:** who signs off, and what evidence is mandatory?

### 15.5 Closing statement

The internal financial system is materially complete and well defended. The external financial system is not built. I-7 therefore remains **open** and should be tracked as two distinct tracks:

- **Track 1 (engineering, can start now):** Group A.
- **Track 2 (commercial/external, gated):** Groups B, C, and D.

I-7 may only be declared complete when both tracks have passed their respective acceptance gates. No adapter, schema, migration, sandbox test, or seeded row in this assessment constitutes evidence of a working provider or bank integration.

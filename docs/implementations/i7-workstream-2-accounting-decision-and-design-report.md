# NEXCARGO — I-7 WORKSTREAM 2
## Complete Financial Accounting: Refunds, Fees, Clearing & Chargebacks
### Stage A — Accounting Model and LA Decision Register

**Document type:** Decision-ready accounting review and implementation design (Stage A)
**Repository:** `G:\NexCargo\nexcargov2`
**Branch / HEAD verified:** `main` / `37a755f313648ed28bd72b75e9de85b594c10dd6`
**Baseline relationship:** `origin/main...HEAD` = `0 1` (no reset, no commit, no push performed)
**Environment:** development repository and development Supabase project only
**Prepared:** 2026-12-04
**Status:** Stage A complete. No policy-dependent accounting change has been implemented. Stage B is not started and requires the LA decisions in §11.

**Evidence classes used in this report**
1. **Authoritative specification** — ESS-001F, MOD-005, MOD-013 and the governance record.
2. **Live development database introspection** — catalog, constraints, ACLs, function bodies, data snapshot.
3. **Repository implementation** — migrations, services, routes and tests.
4. **Prior accepted decisions** — I-7.4.1, I-7.4.2 and I-7 Workstream 1 reports.

Migration filenames are not treated as proof. Static tests are not treated as behavioural verification. Development data is not treated as production evidence. No provider call was made and no financial value moved.

---

## 1. Executive Summary

Workstream 1 correctly separated **external refund execution** from **accounting recognition**. The current dev implementation confirms that separation in behaviour: `confirm_refund_via_webhook` moves a refund to `CONFIRMED` and explicitly writes **no** `financial_schema.financial_ledger_entries` rows. That was the right interim decision, but it leaves the ledger incomplete.

The accounting review finds that the remaining gap is not just "add a refund ledger pair". Four structural facts drive the design:

1. **Refund value is capped per payment intent, not per escrow.** In dev, one escrow of `500,000.00 MZN` has **three** `CONFIRMED` payment intents of `500,000.00 MZN` each. The current refund rules would allow up to `1,500,000.00 MZN` of authorized refunds against a `500,000.00 MZN` escrow. This is a live, demonstrable over-refund defect, not a theoretical one.
2. **Settlement releases ignore refunds.** `execute_settlement` computes the remaining releasable amount as `escrow.amount − EXECUTED settlements`. It does not subtract confirmed or reserved refunds. A refund can therefore be followed by a settlement that releases the original full balance.
3. **The ledger is a transfer mirror, not a chart of accounts.** Rows carry `source`, `destination`, `debit_credit_type` and `entry_sequence` with no account registry. Balance is asserted by each RPC, not by a database invariant. The protected payment function writes a two-row chain that is arithmetically zero-sum but not a conventional double-entry posting. This is workable only if the LA explicitly accepts the mirror semantics (the prior consolidated assessment raised this as R8).
4. **Chargebacks have no model at all.** There is no table, no journal type, no status, no authority and no provider ingress. They cannot be safely collapsed into the refund lifecycle.

The recommended Stage B model is deliberately minimal and forward-only:

- Keep the internal ledger as a **non-custodial transfer mirror**, explicitly accepted by the LA, with a canonical account vocabulary and a database-enforced per-transaction balance invariant.
- Make **external provider confirmation** the sole accounting recognition event, written atomically in the same transaction as the status change.
- Compute refundable balance at **escrow level**, net of executed settlements, in-flight settlement obligations, confirmed refunds and authorized refunds.
- Add **proportional commission reversal** only for the settled portion of a post-settlement refund; pre-settlement refunds have no recognized commission to reverse.
- Treat **post-settlement refunds** as a separate recovery obligation, never as a retroactive reversal of a confirmed settlement.
- Treat **chargebacks** as a separate financial case with a distinct journal type, provider-driven notification and no automatic reversal of confirmed settlement.
- Extend the ledger and refund schemas with nullable audit/linkage columns; do not modify the eight protected I-6/I-7 functions.

**Verdict:** Stage A is complete and decision-ready. Stage B is **PENDING LA** on eight accounting decisions (D1–D8). Real provider execution and provider-side processing-fee treatment remain **BLOCKED EXTERNAL**.

---

## 2. Governing Document Inventory and Relevant Sections

### 2.1 Authoritative financial sources

| Document | Status | Sections used | What they establish |
|---|---|---|---|
| `docs/ess/ess-001-appendix-f-financial-integration-architecture.md` | ESS-001F, v1.0, “Authoritative Source of Truth”, CRITICAL | §2.1 No Custody; §2.2 Bank-of-Record; §2.3 Event-Driven Money Movement; §2.4 Dual-Ledger; §4 Payment Channels; §5 Escrow Lifecycle/Rules; §6 Settlement Types/Rules; §7 Ledger System; §8 Reconciliation; §9 Fraud; §10 AI Restrictions; §11 Failure Modes; §13 Audit; §15 Admin Oversight | NexCargo never holds funds; bank/provider is the sole execution authority; the internal ledger is a read-only mirror derived from external transactions; ledger entries are append-only and corrected by adjustment entry; settlement requires bank confirmation and idempotency; refund settlement is a settlement type for failed shipment reversal; AI cannot execute, approve or mutate financial state. |
| `docs/modules/mod-013-ai-erps-payments-escrow-settlement-and-financial-infrastructure-layer.md` | MOD-013 v1.0 | §3.1–§3.7; §4.1 Escrow; §4.2 Payment Transaction; §4.3 Settlement Request; §4.4 Financial Ledger Mirror; §4.6 Refund Instruction; §4.7 Transaction Fee; §5.1–§5.5; §6.5–§6.7; §7.1–§7.8; §8 Events; §12 Builder obligations | Logical objects and state vocabulary; settlement types `FULL / MILESTONE / REFUND`; refund types `FULL / PARTIAL / SPLIT_SETTLEMENT`; fee types `PLATFORM_COMMISSION / PAYMENT_PROCESSING / CURRENCY_CONVERSION`; every transaction double-entry recorded; ledger immutable; platform issues instructions only; bank executes. |
| `docs/modules/mod-005-ai-erps-escrow-and-payment-management.md` | MOD-005 v1.0 | §3.1–§3.5; §4.1 Escrow; §4.2 Payment Intent; §4.3 Settlement; §4.4 Dispute/Refund; §7.2–§7.4; §7.6 | Logical escrow/wallet representation; payment intent statuses; settlement finalisation; bank holds funds; internal wallet is a ledger representation, not custody; reconciliation flagging, not auto-correction. |

### 2.2 Governance and prior decisions

| Source | Relevance |
|---|---|
| `docs/implementations/i7-4-1-refund-authority-completion-report.md` | Accepted refund authority model; no funds moved; MODERATOR excluded. |
| `docs/implementations/i7-4-2-refund-execution-confirmation-completion-report.md` | Accepted refund execution lifecycle; accounting explicitly deferred (D4/D5/D6). |
| `docs/implementations/i7-workstream-1-financial-integrity-completion-report.md` | Accepted separation of external confirmation from accounting recognition; reconciliation repair; recovery RPCs. |
| `docs/implementations/i7-consolidated-completion-assessment.md` | Prior risk register R1–R12 and decisions D1–D8; R8 (ledger is not a chart of accounts) is directly in scope here. |
| `docs/governance/nexcargo-development-state.md` | HAO decisions and authority records referenced by ESS-001F §15. |
| PROMPT 0 v1.3 | Cited by ESS-001F/MOD-013 as the permission source. No local `PROMPT 0` file was found in the repository; authority is therefore taken from the module documents’ quotations of it. This is an evidence limitation, not a reason to invent authority. |

### 2.3 Implementation sources inspected

- Migrations `007`, `030`, `052`, `055`, `076`, `077`, `078`, `082`, `085`, `088`, `089`, `090`, `091`, `092`, `093`, `094`, `095`.
- `web/src/infrastructure/services/{payment-initiation-service,settlement-execution-service,refund-authorization-service,refund-execution-service}.ts`.
- `web/src/modules/mod-013-financial-infrastructure/domain/services/{ledger-entry-service,reconciliation-service}.ts`.
- `web/src/app/api/{payments,settlements,refunds,disputes,reconciliation,webhooks}/**`.
- `web/src/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring.ts`.
- Live dev catalog and function bodies for all financial RPCs.

---

## 3. Existing Accounting Model (Reconstructed)

### 3.1 The architecture in one line

NexCargo is a **non-custodial coordinator**. The bank or authorised payment provider holds and moves money. NexCargo maintains logical escrow state and an internal, read-only ledger mirror for reconciliation, analytics and audit. It never holds a balance and cannot execute a financial movement.

### 3.2 Financial lifecycle as currently implemented

| Stage | Current implementation | Ledger effect | Recognition |
|---|---|---|---|
| Payment initiation | `initiate_payment_intent` creates `payment_intents` and advances escrow toward funding | None | None |
| Payment confirmation | `confirm_payment_via_webhook` (service_role) sets intent `CONFIRMED`, escrow `FUNDS_LOCKED` | `TXN-PAY-<intent_id>`: two `PAYMENT` rows, both `ALIGNED` | Provider callback is the external event; ledger written atomically |
| Settlement request | `create_settlement_request` creates `PENDING` | None | None |
| Settlement approval | `approve_settlement` sets `APPROVED` | None | None |
| Settlement instruction | `execute_settlement` requires `COMPLETED` contract, computes fee/payout, sets `bank_execution_reference='STL-INSTR-<id>'`, `funds_moved=false` | `TXN-STL-INSTR-<id>`: `FEE` pair (seq 1–2) and `SETTLEMENT` pair (seq 3–4), all `PENDING` | **Not recognized** |
| Settlement confirmation | `confirm_settlement_via_webhook` (service_role) validates instruction, amount, currency, recipient; sets settlement `EXECUTED`, escrow `RELEASED` or `PARTIAL_RELEASE` | Existing instruction rows set `ALIGNED` and `external_ledger_reference` | Provider confirmation is the recognition event |
| Refund request | `create_refund_request` creates `REQUESTED` | None | None |
| Refund authorization | `authorize_refund_request` sets `AUTHORIZED` | None | None |
| Refund instruction | `prepare_refund_instruction` creates `refund_outbound_instructions` `PREPARED` | None | None |
| Refund submission/acceptance | `submit_refund_execution` (service_role) sets instruction `SUBMITTED/ACCEPTED/FAILED/REJECTED`; only `ACCEPTED` sets refund `AWAITING_EXTERNAL_CONFIRMATION` | None | None |
| Refund external confirmation | `confirm_refund_via_webhook` (service_role) validates reference/amount/currency/recipient; sets instruction and refund `CONFIRMED` | **None** | External confirmation only; accounting `DEFERRED` |
| Dispute hold | `raise_dispute_hold` sets escrow `DISPUTE_HOLD` | None | None |
| Dispute resolution | `resolve_dispute_financial_outcome` records `RELEASE_TO_TRANSPORTER`, `REFUND_TO_SHIPPER` or `SPLIT_SETTLEMENT`; escrow stays `DISPUTE_HOLD` | None | None; separate instrument required |
| Chargeback | **No model** | **None** | **None** |

### 3.3 Account vocabulary currently written

The ledger has no account registry. Accounts are free-text `source`/`destination` strings. The values currently written by the authoritative RPCs are:

- `SHIPPER_PAYMENT_<payment_method>`
- `ESCROW_HOLD_<escrow_id>`
- `AVAILABLE_FUNDS_<escrow_id>`
- `PLATFORM_FEE_ACCOUNT`
- `PLATFORM_REVENUE_<currency>`
- `TRANSPORTER_PAYABLE_<escrow_id>`
- `EXTERNAL_SETTLEMENT_<currency>`

There are no canonical refund, chargeback, reversal or adjustment accounts.

### 3.4 Fee model currently implemented

- `platform_fee_config` holds `default_platform_fee`; current dev value is `5.00`, currency `MZN`, `effective_from 2026-11-25`.
- `execute_settlement` computes `platform_fee = ROUND(authoritative_amount × fee_percentage / 100, 2)` and `transporter_payout = authoritative_amount − platform_fee`.
- The fee is deducted from the transporter payout. The commission is therefore borne by the transporter.
- No fee is recognized at payment. Fee recognition occurs when the settlement instruction entries are marked `ALIGNED` at settlement confirmation.
- There is no fee-reversal or adjustment path.

### 3.5 Refundable balance currently implemented

`create_refund_request` and `authorize_refund_request` compute:

```
remaining = payment_intent.amount
          − SUM(refund_instructions.amount
                WHERE payment_intent_id = intent
                  AND status IN ('AUTHORIZED','AWAITING_EXTERNAL_CONFIRMATION','CONFIRMED'))
```

There is no escrow-level cap, no settlement deduction and no in-flight-settlement deduction. `FULL` must equal the current per-intent remaining; `PARTIAL` may be any positive amount up to it.

### 3.6 Ledger invariants currently enforced

| Invariant | Current state |
|---|---|
| Every transaction has equal debit and credit totals | Asserted inside each RPC; **not** a database constraint |
| Every row has a positive amount | `CHECK (amount > 0)` |
| Currency is one of MZN/USD/ZAR | `CHECK` |
| Entry type is one of ESCROW/PAYMENT/SETTLEMENT/FEE/REFUND | `CHECK` |
| Entry sequence is 1–4 | `CHECK` |
| One row per transaction/sequence | `UNIQUE (transaction_reference, entry_sequence)` |
| Append-only / immutable | No UPDATE/DELETE grants; audit trigger; SECDEF writes only; no immutability trigger |
| Reversal linkage | None; by naming convention only |
| No duplicate recognition | Unique pair + existence checks in RPCs |
| No recognition from internal instruction | Enforced for settlement (PENDING until external confirmation); correctly enforced for refund (no ledger at all) |

---

## 4. Current Implementation and Schema Findings

### 4.1 Live schema inventory (development)

Eight financial tables exist in `financial_schema`:

| Table | Rows (dev) | Writes | RLS |
|---|---:|---|---|
| `escrow_records` | 1 | SECDEF RPCs only | enabled |
| `payment_intents` | 3 | SECDEF RPCs only | enabled |
| `settlement_requests` | 2 | SECDEF RPCs only | enabled |
| `financial_ledger_entries` | 6 | SECDEF RPCs only | enabled |
| `refund_instructions` | 0 | SECDEF RPCs only | enabled |
| `refund_outbound_instructions` | 0 | SECDEF RPCs only | enabled |
| `provider_webhook_events` | 0 | SECDEF RPCs only | enabled |
| `platform_fee_config` | 1 | SECDEF RPCs only | enabled |

**Grant posture:** for all eight tables, `anon` has no grant; `authenticated` and `service_role` have **SELECT only** on the tables that expose data. `refund_outbound_instructions` and `provider_webhook_events` expose no direct grants. There are **no INSERT/UPDATE/DELETE grants** to client or service roles on any financial table. All writes are therefore `SECURITY DEFINER` RPC writes owned by `postgres`. This is a strong posture and must be preserved in Stage B.

**RLS posture:** all eight tables have RLS enabled. Financial reads are limited to counterparties, ADMIN/SUPER_ADMIN and the creator; MODERATOR is excluded from refunds. No write policies exist for `authenticated`.

### 4.2 Key function behaviour confirmed live

| Function | ACL | Accounting behaviour |
|---|---|---|
| `confirm_payment_via_webhook` | service_role only | Writes `TXN-PAY-<id>`; `ALIGNED`; asserts escrow amount/currency match; asserts one funding per escrow. Protected by 088 hash. |
| `execute_settlement` | authenticated (shipper or ADMIN/SUPER_ADMIN) | Writes `TXN-STL-INSTR-<id>`; fee + payout rows `PENDING`; `funds_moved=false`; uses `remaining = escrow.amount − EXECUTED settlements`; does **not** subtract refunds. |
| `confirm_settlement_via_webhook` | service_role only | Requires issued instruction, `COMPLETED` contract, exact amount/currency/recipient, balanced instruction ledger; sets rows `ALIGNED`, settlement `EXECUTED`, escrow `RELEASED/PARTIAL_RELEASE`. |
| `create_refund_request` | authenticated (participant/ADMIN/SUPER_ADMIN) | Per-intent balance only; optional dispute must be `RESOLVED` with `REFUND_TO_SHIPPER` or `SPLIT_SETTLEMENT`. |
| `authorize_refund_request` | authenticated (ADMIN/SUPER_ADMIN) | Per-intent balance only; `FULL` must equal remaining. |
| `prepare_refund_instruction` | authenticated (ADMIN/SUPER_ADMIN) | Creates `RFDI-<uuid>` `PREPARED`; retry cap from failed count; no ledger. |
| `submit_refund_execution` | service_role only | Only `ACCEPTED` moves refund to `AWAITING_EXTERNAL_CONFIRMATION`; no ledger. |
| `confirm_refund_via_webhook` | service_role only | Sets refund/instruction `CONFIRMED`; no ledger; returns `accounting_status='DEFERRED'`, `accounting_recognized=false`. |
| `recover_refund_instruction` | service_role only | `FAILED` instruction → `PREPARED`; refund → `AUTHORIZED`; bounded by retry cap. |
| `recover_failed_settlement_instruction` | SUPER_ADMIN | `FAILED` settlement → `PENDING`; clears instruction ref; reason required; retry cap 3. |
| `resolve_dispute_financial_outcome` | ADMIN/SUPER_ADMIN | Records outcome only; no amounts, no ledger, no funds. |
| `advance_escrow_state` | postgres only (internal callers) | Enforces transitions; non-privileged callers may not enter `FUNDS_CONFIRMED/FUNDS_LOCKED`, close, or leave `DISPUTE_HOLD`; release requires an `EXECUTED` settlement. |

### 4.3 Live development data snapshot (not acceptance evidence)

```
escrow_records:              1  state ESCROW_CLOSED, 500,000.00 MZN, external_transaction_ref NULL
payment_intents:             3  all CONFIRMED, each 500,000.00 MZN, same escrow
settlement_requests:         2  one PENDING 500,000.00; one EXECUTED 500,000.00
financial_ledger_entries:    6  legacy refs pay-<uuid> and settle-<uuid>
refund_instructions:         0
refund_outbound_instructions:0
platform_fee_config:         1  default_platform_fee = 5.00
```

This snapshot proves the data was produced by an older/legacy path: three confirmed intents cannot be produced by the current single-funding guard, the escrow is closed with a null provider reference, and the ledger references do not match the canonical `TXN-*` scheme. It must not be used as Stage B acceptance evidence.

### 4.4 Gap register

| ID | Gap | Severity | Evidence |
|---|---|---|---|
| G1 | A confirmed refund writes no ledger; accounting is not recognized | Critical | `confirm_refund_via_webhook` returns `accounting_status='DEFERRED'`, no INSERT |
| G2 | Refundable balance is per intent, not per escrow; over-refund is possible | Critical | `create_refund_request` / `authorize_refund_request`; dev has 3 × 500,000 intents against one 500,000 escrow |
| G3 | Settlement release ignores refunds | Critical | `execute_settlement` computes remaining from `escrow.amount − EXECUTED settlements` only |
| G4 | Post-settlement refund has no recovery model | Critical | No settlement link on `refund_instructions`; no receivable; refund can be raised after full release |
| G5 | Fee reversal is undefined | High | No reversal path; fee recognized at settlement |
| G6 | Ledger account semantics are ambiguous | High | Free-text `source`/`destination`; chained rows; no account registry |
| G7 | No reversal/adjustment linkage | High | No `reversal_of` column; convention only |
| G8 | Chargebacks have no model | High | No table, RPC, route, status or entry type |
| G9 | Reconciliation excludes refunds and fee reversals; FULL settlement amount can diverge from the authoritative release | High | `reconciliation-service.ts` takes payment intents + ledger + settlements only; `execute_settlement` does not update `settlement_amount` for `FULL` |
| G10 | `SPLIT_SETTLEMENT` records no allocation amounts | High | `dispute_cases` has `resolution_outcome` text only |
| G11 | Accounting status is not persisted on the refund | Medium | Returned only in JSON; no `accounting_status` column |
| G12 | Balance is enforced only inside RPCs | Medium | No deferred constraint trigger |
| G13 | Refund reconciliation has no external-evidence rule | Medium | No refund ledger and no refund reconciliation check |
| G14 | Provider processing fees are not modelled | Medium | `fee_type` includes `PAYMENT_PROCESSING`, but no data or rule |
| G15 | `financial_ledger_entries` has no foreign key to any financial object | Medium | `transaction_reference` is free text; conventions differ across migrations |
| G16 | Commission is computed on each settlement release, not on the original payment | Medium | Multiple milestone settlements create attribution ambiguity |
| G17 | Development data violates current invariants | Medium | 3 × 500,000 confirmed intents; legacy ledger refs; closed escrow with null provider ref |

### 4.5 Migration context

Applied development migrations through `095_i7_ws1_settlement_caller_scope`:

```
20261203094431  095_i7_ws1_settlement_caller_scope
20261203093417  094_i7_ws1_financial_integrity_repair
20261203083331  093_i742_refund_confirm_idempotency
20261202140829  092_i742_refund_external_confirmation
20261202140803  091_i742_refund_outbound_instructions
...
```

Stage B must add new forward-only migrations (`096+`). It must not replay, rewrite or renumber `091–095`.

### 4.6 Protected functions

The eight I-6/I-7 protected function hashes pinned by `088` remain unchanged, including `confirm_payment_via_webhook` and `approve_settlement`. Stage B must preserve them. `confirm_refund_via_webhook` is not one of the eight, so it can be re-created in a new migration, but its prior hash must be recorded and the change justified.

---

## 5. Refund Accounting Model

### 5.1 The seven milestones

The model must keep these distinct, as required by the workstream:

| # | Milestone | Current status representation | Accounting meaning |
|---|---|---|---|
| 1 | Refund requested | `refund_instructions.status = REQUESTED` | No obligation recognized; no funds reserved |
| 2 | Refund authorized | `AUTHORIZED` | Internal approval; refundable balance reserved; no external movement |
| 3 | Refund instruction prepared | `AUTHORIZED` + `refund_outbound_instructions.PREPARED` | Instruction exists; nothing submitted |
| 4 | Refund submitted or accepted | `AWAITING_EXTERNAL_CONFIRMATION` + instruction `SUBMITTED/ACCEPTED` | Provider has the request; acceptance is not execution |
| 5 | External refund execution confirmed | refund `CONFIRMED` + instruction `CONFIRMED` | Provider confirms funds moved |
| 6 | Refund accounting recognized | **Not represented today** | Ledger posting exists and is balanced |
| 7 | Refund accounting reconciled | **Not represented today** | Ledger matches provider evidence and escrow balance |

### 5.2 Recommended recognition rule

**External provider confirmation is the only event that may create refund ledger entries.** No ledger entry may be created at request, authorization, preparation, submission or acceptance. This follows ESS-001F §2.3/§6.3/§7.1 and MOD-013 §7.2.

Accounting recognition must be **atomic** with the confirmation status change:

- If the ledger write fails, the refund must remain unconfirmed.
- If the refund is already `CONFIRMED`, a duplicate callback must return idempotently without a second ledger write.
- The ledger transaction reference should be `TXN-REFUND-<refund_id>` (one recognition per refund).
- A reversal or adjustment uses a new reference and links to the original via `reversal_of_transaction_reference`.

### 5.3 Recommended journal templates

The exact accounts depend on D2 (ledger model) and D6 (post-settlement treatment). The templates below are the minimum consistent set.

**A. Full or partial refund before settlement (funds still held)**

| Leg | Account | Debit | Credit |
|---|---|---|---:|---:|
| 1 | `AVAILABLE_FUNDS_<escrow_id>` (reduce releasable mirror) | X | |
| 2 | `EXTERNAL_REFUND_CLEARING_<currency>` (outflow mirror) | | X |

No fee reversal: no commission was recognized before settlement.

**B. Refund after settlement (funds already released)**

A post-settlement refund is **not** a reversal of the confirmed settlement. It is a new recovery obligation.

| Leg | Account | Debit | Credit |
|---|---|---|---:|---:|
| 1 | `REFUND_RECEIVABLE_TRANSPORTER_<currency>` (recovery asset) | X − F | |
| 2 | `PLATFORM_COMMISSION_REVERSAL_<currency>` (contra-revenue) | F | |
| 3 | `EXTERNAL_REFUND_CLEARING_<currency>` | | X |

Where `X` is the refund amount and `F` is the approved proportional commission reversal. If the platform absorbs the amount instead of recovering from the transporter, leg 1 becomes `REFUND_LOSS_<currency>` and requires SUPER_ADMIN Tier 2 approval under ESS-001F §15.9.

**C. Commission reversal only (if separated from the refund journal)**

| Leg | Account | Debit | Credit |
|---|---|---|---:|---:|
| 1 | `PLATFORM_COMMISSION_REVENUE_<currency>` | F | |
| 2 | `PLATFORM_COMMISSION_REVERSAL_<currency>` | | F |

The LA should choose whether B or C is the canonical form. B is recommended because it keeps the refund and its fee consequence in one auditable transaction.

**D. Failed or rejected refund execution**

No ledger entry. The refund reservation remains in `AUTHORIZED` (or the instruction is `FAILED` and recoverable). A terminal failure that exhausts the retry budget requires an explicit release of the reservation; that release is an internal state change, not a ledger recognition.

### 5.4 Status and accounting fields

Recommended additions to `refund_instructions`:

| Column | Type | Purpose |
|---|---|---|
| `accounting_status` | `VARCHAR(20)` check `DEFERRED / PENDING / RECOGNIZED / REVERSED / NOT_APPLICABLE` | Persist the accounting milestone; do not overload `status` |
| `accounting_recognized_at` | `TIMESTAMPTZ` | When recognition occurred |
| `ledger_transaction_reference` | `VARCHAR(100)` | Link to `TXN-REFUND-<id>` |
| `settlement_request_id` | `UUID` nullable FK | The settlement whose release is being refunded, when post-settlement |

`refund_instructions.status` remains the external-execution lifecycle. `accounting_status` is the accounting lifecycle. This preserves the required separation.

### 5.5 Amount and evidence validation

At confirmation, in addition to the current checks (provider reference, amount, currency, recipient), Stage B must require:

- The refund is bound to an authorized refund and an `ACCEPTED` instruction.
- The confirmed amount equals the authorized refund amount (tolerance 0.005).
- The confirmed currency equals the refund currency.
- The confirmed recipient equals the booking shipper.
- The refundable balance still supports the refund (no intervening settlement/refund consumed it).
- The provider execution reference is recorded on both the instruction and the ledger (`external_ledger_reference`).
- No ledger entry is written unless all of the above pass.

---

## 6. Commission Reversal Model

### 6.1 Current behaviour

- Commission is configured in `platform_fee_config`; current dev value `5.00%`.
- Commission is calculated at settlement instruction time on the authoritative release amount, deducted from the transporter payout.
- Commission is recognized when the settlement instruction rows become `ALIGNED` at settlement confirmation.
- No commission is recognized at payment confirmation.
- No reversal path exists.

### 6.2 Authority

- MOD-013 §4.7: fees are applied at booking or settlement; fee structure is Admin configuration inside approved policy; the fee model or exceptional arrangement is SUPER_ADMIN commercial authorization; a change has no retroactive effect on signed contracts, existing bookings or in-flight settlements.
- ESS-001F §15.2: the same non-retroactivity rule; configuration cannot alter historical ledger entries.
- The established commercial model charges commission to the transporter (user-stated and reflected in `execute_settlement`).

No authoritative document states whether commission is reversed on refund. This is a genuine LA decision.

### 6.3 Options

| Option | Description | Financial consequence | Technical consequence | Recommendation |
|---|---|---|---|---|
| A. No reversal | Platform keeps commission on refunded value | Platform earns on reversed transport; simplest; may be commercially indefensible | No new journal | Reject |
| B. Proportional reversal on the settled portion | Reverse `recognized_commission × (post_settlement_refund ÷ total_settled_amount)`, capped at recognized commission; no reversal for pre-settlement refunds | Platform gives up commission in proportion to refunded settled value | Requires a contra-revenue journal and a deterministic allocation | **Recommend** |
| C. Full reversal on full refund, none on partial | Full refund reverses all commission; partial reverses none | Discontinuous; partial refunds under-reverse | Simple rule, but inequitable | Reject |
| D. Fault-based conditional | Reverse only when the dispute outcome assigns fault to transporter/platform | Commercially precise; requires adjudication rules not present in authority | Complex; needs a new decision matrix | Not now |

### 6.4 Recommended rule (Option B)

```
recognized_commission(escrow) =
    SUM(fee ledger debit amounts recognized for the escrow)

post_settlement_refund =
    MAX(0, refund_amount − remaining_held_before_refund)

total_settled_amount =
    SUM(EXECUTED settlement authoritative amounts for the escrow)

reversal =
    MIN(
        recognized_commission(escrow) − cumulative_prior_reversals(escrow),
        ROUND(recognized_commission(escrow) × post_settlement_refund / total_settled_amount, 2)
    )
```

- Pre-settlement refunds: `post_settlement_refund = 0` → no reversal.
- Partial post-settlement refunds: proportional reversal.
- Full post-settlement refund: reversal equals the remaining recognized commission.
- Cumulative reversals can never exceed recognized commission and can never be negative.
- The reversal is recorded as a contra-revenue entry linked to the refund via `TXN-REFUND-<id>` or a separate `TXN-FEE-REV-<id>`.
- Commission rates are not changed and historical settlements are not rewritten.

### 6.5 Multiple settlements and milestones

If an escrow has multiple milestone settlements, commission is recognized per release. The reversal must identify which settlement(s) the refunded amount relates to. The recommended allocation order is:

1. Reduce the un-settled held balance first.
2. Apply any excess to the most recent settled release (LIFO), then earlier releases.
3. Calculate the reversal against the commission recognized on the affected release(s).

This is deterministic and auditable. The LA must approve the allocation order if it is not implied by D1.

### 6.6 Provider processing fees

`fee_type` includes `PAYMENT_PROCESSING` and `CURRENCY_CONVERSION`, but no provider processing fee is captured anywhere. These are provider-side charges and depend on contracts that do not exist. They are **BLOCKED EXTERNAL** and must not be invented. The internal commission model covers `PLATFORM_COMMISSION` only until the LA authorizes a provider-fee model.

---

## 7. Clearing-Account Model

### 7.1 What exists

The ledger is a mirror with free-text accounts. A "transaction" is a group of 2 or 4 rows sharing `transaction_reference`. Each row has a `DEBIT`/`CREDIT` type, an amount, a `source` and a `destination`. There is no account table, account type, journal header or per-account balance.

The current payment pair is:

```
seq 1  DEBIT   SHIPPER_PAYMENT_<method> → ESCROW_HOLD_<escrow>
seq 2  CREDIT  ESCROW_HOLD_<escrow>     → AVAILABLE_FUNDS_<escrow>
```

The current settlement group is:

```
seq 1  DEBIT   AVAILABLE_FUNDS_<escrow> → PLATFORM_FEE_ACCOUNT
seq 2  CREDIT  PLATFORM_FEE_ACCOUNT     → PLATFORM_REVENUE_<currency>
seq 3  DEBIT   AVAILABLE_FUNDS_<escrow> → TRANSPORTER_PAYABLE_<escrow>
seq 4  CREDIT  TRANSPORTER_PAYABLE_<escrow> → EXTERNAL_SETTLEMENT_<currency>
```

These are **transfer chains**, not conventional double-entry postings. The aggregate debit total equals the credit total, but the economic meaning of `source`/`destination` is ambiguous and the payment pair is not an exact reversal.

### 7.2 Options

| Option | Description | Consequence |
|---|---|---|
| A. Accept the transfer mirror as-is | Define `DEBIT` = value leaves `source`, `CREDIT` = value enters `destination`; keep free-text accounts; add only the missing refund accounts | Minimum change; preserves protected functions; requires explicit LA acceptance of mirror semantics; weaker reporting |
| B. Accepted mirror + enforced invariants + linkage | Option A plus a database-level per-transaction balance check and `reversal_of` linkage; canonical account vocabulary; no full chart of accounts | Recommended; auditable and implementable forward-only; no protected-function changes |
| C. Full chart of accounts | Account registry, account types, journal headers, posting rules | Correct long-term but disproportionate; requires rewriting protected functions and historical data; not authorized by current evidence |

**Recommendation: Option B.** It satisfies "minimum accounts, journal types and relationships needed to produce balanced, auditable records" without inventing a bank-like ledger.

### 7.3 Recommended canonical accounts

| Account | Type | Used for |
|---|---|---|
| `SHIPPER_PAYMENT_<CHANNEL>` | External inflow clearing | Payment funding |
| `ESCROW_HOLD_<escrow_id>` | Escrow mirror | Funds held at bank |
| `AVAILABLE_FUNDS_<escrow_id>` | Releasable mirror | Amount eligible for release/refund |
| `PLATFORM_FEE_ACCOUNT` | Commission clearing | Fee calculation |
| `PLATFORM_REVENUE_<currency>` | Commission revenue | Recognized commission |
| `TRANSPORTER_PAYABLE_<escrow_id>` | Payable | Amount owed to transporter |
| `EXTERNAL_SETTLEMENT_<currency>` | External outflow clearing | Settlement paid out |
| `EXTERNAL_REFUND_CLEARING_<currency>` | External outflow clearing | Refund paid out |
| `PLATFORM_COMMISSION_REVERSAL_<currency>` | Contra-revenue | Commission reversal |
| `REFUND_RECEIVABLE_TRANSPORTER_<currency>` | Receivable | Post-settlement recovery |
| `REFUND_LOSS_<currency>` | Expense | Platform-absorbed post-settlement refund |
| `CHARGEBACK_CLEARING_<currency>` | External clearing | Chargeback movement |
| `CHARGEBACK_RECEIVABLE_<currency>` | Receivable | Chargeback recovery |
| `ADJUSTMENT_SUSPENSE_<currency>` | Suspense | Governed adjustment only |

These are **logical mirror labels**, not bank accounts. They do not imply custody, ownership or a bank-like escrow operator.

### 7.4 Journal types

Existing `entry_type` values: `ESCROW`, `PAYMENT`, `SETTLEMENT`, `FEE`, `REFUND`.

Recommended additions (forward-only, if D5 is approved):

- `CHARGEBACK`
- `ADJUSTMENT`

`REFUND` covers ordinary refunds and fee reversals via `reversal_of_transaction_reference`; a separate `FEE_REVERSAL` type is optional and can be avoided by using `FEE` with a reversal link.

### 7.5 Preserving protected functions

`confirm_payment_via_webhook` is protected and writes the existing chained pair. Stage B must not change it. The accepted mirror semantics therefore apply to existing rows. New refund rows use the same two-row convention:

- Row 1: `DEBIT`, `source = AVAILABLE_FUNDS_<escrow>`, `destination = EXTERNAL_REFUND_CLEARING_<currency>`.
- Row 2: `CREDIT`, `source = AVAILABLE_FUNDS_<escrow>`, `destination = EXTERNAL_REFUND_CLEARING_<currency>`.

This makes the two rows an exact transfer pair and is unambiguous even under the existing schema. It also means the balance check is trivial for refunds. A database trigger can enforce that all rows in one transaction have the same source/destination pair when `entry_type = 'REFUND'`, and that debit total equals credit total for every transaction.

---

## 8. Partial Refund and Refundable-Balance Model

### 8.1 The defect, with proof

Current formula (per intent):

```
remaining_intent = intent.amount − SUM(authorized/awaiting/confirmed refunds for that intent)
```

Dev data:

```
escrow:          500,000.00 MZN
payment intents: 3 × 500,000.00 MZN (all CONFIRMED, same escrow)
```

The current rules would permit up to `1,500,000.00 MZN` of refunds against a `500,000.00 MZN` escrow. Even on a clean single-intent escrow, a refund can be authorized after the settlement has already released the full balance, because settlement releases are not deducted.

### 8.2 Recommended definition

```
confirmed_funding(escrow) =
    SUM(payment_intents.amount WHERE status = 'CONFIRMED')

executed_settlements(escrow) =
    SUM(settlement_requests.authoritative_amount WHERE approval_status = 'EXECUTED')

in_flight_settlements(escrow) =
    SUM(settlement_requests.settlement_amount
        WHERE approval_status IN ('APPROVED')
          AND bank_execution_reference IS NOT NULL)

confirmed_refunds(escrow) =
    SUM(refund_instructions.amount WHERE status = 'CONFIRMED')

reserved_refunds(escrow) =
    SUM(refund_instructions.amount
        WHERE status IN ('AUTHORIZED', 'AWAITING_EXTERNAL_CONFIRMATION'))

refundable_balance(escrow) =
    confirmed_funding
  − executed_settlements
  − in_flight_settlements
  − confirmed_refunds
  − reserved_refunds
```

Notes:

- `settlement_requests.authoritative_amount` does not exist today. Stage B can either add it or use the settlement ledger debit total for `EXECUTED` settlements. The existing `settlement_amount` is not reliable for `FULL` settlements when the remaining balance differs from the requested amount.
- `confirmed_funding` should be capped by the escrow amount and by the single-funding guard. Legacy multi-intent data must be excluded from acceptance evidence.
- If the escrow has multiple confirmed intents from a legacy path, the balance must be computed from the escrow amount, not the sum of intents. The recommended formula uses `MIN(escrow.amount, confirmed_funding)` as an additional guard.
- The balance must be computed under a `FOR UPDATE` lock on the escrow row and, where relevant, the payment intent row.

### 8.3 Reservation point

| Step | Balance check | Reservation |
|---|---|---|
| Request | Check availability; do not reserve | None |
| Authorize | Re-check under escrow lock; reserve | `AUTHORIZED` counted in `reserved_refunds` |
| Prepare | Re-check; no change | Still reserved |
| Submit/accept | Re-check; no change | Still reserved |
| Confirm | Re-check; convert reservation to confirmed | `CONFIRMED` counted in `confirmed_refunds` |
| Reject | Release reservation | `REJECTED` excluded |
| Fail (recoverable) | Keep reservation | `AUTHORIZED` |
| Terminal fail / exhausted | Explicit governed release required | Decision required |

Reserving only at authorization avoids a participant blocking escrow with unapproved requests while preventing concurrent authorizations from over-committing.

### 8.4 Partial refund rules

1. Each refund is a separate `refund_instructions` row with its own idempotency key.
2. Cumulative refunds per escrow cannot exceed `refundable_balance`.
3. `FULL` must equal the remaining refundable balance at authorization.
4. `PARTIAL` may be any positive amount up to the remaining balance.
5. Allocation order: un-settled held balance first; excess is post-settlement (see D6).
6. Rounding: amounts are `DECIMAL(12,2)`; all comparisons use a `0.005` tolerance and round half-up.
7. Concurrency: `FOR UPDATE` on the escrow and the payment intent; the authorization step is the serialization point.
8. A confirmed partial refund does not change the payment intent status; a confirmed full refund sets it to `REFUNDED` (D7).
9. A partial refund does not close the escrow; the remaining balance stays available for settlement or further refunds.
10. A refund cannot be raised against a refunded intent beyond its remaining refundable amount; the escrow-level cap is the final guard.

### 8.5 Worked examples

**Example 1 — clean escrow, pre-settlement full refund**

```
funding 100,000; settled 0; in-flight 0; refunds 0
refundable = 100,000
refund 100,000 FULL → authorized, reserved 100,000
confirm → ledger REFUND pair 100,000; intent REFUNDED; escrow ESCROW_CLOSED
```

**Example 2 — pre-settlement partial refunds**

```
funding 100,000
refund 30,000 PARTIAL → reserved 30,000; refundable 70,000
confirm → confirmed 30,000
refund 70,000 FULL → remaining 70,000; authorized
confirm → intent REFUNDED; escrow closed
```

**Example 3 — post-settlement refund**

```
funding 100,000; settled 100,000 (transporter 95,000; commission 5,000); held 0
refund 100,000 → post_settlement_refund 100,000
commission reversal = min(5,000, round(5,000 × 100,000/100,000)) = 5,000
journal: DEBIT transporter receivable 95,000
         DEBIT commission reversal 5,000
         CREDIT external refund clearing 100,000
```

**Example 4 — mixed (partial settled, partial held)**

```
funding 100,000; settled 40,000; held 60,000
refund 70,000
pre-settlement portion = 60,000 → no fee reversal
post-settlement portion = 10,000
commission recognized = 2,000 (5% of 40,000)
reversal = min(2,000, round(2,000 × 10,000/40,000)) = 500
```

---

## 9. Chargeback Model

### 9.1 Why a chargeback is not an ordinary refund

A chargeback:

- originates from the card network, bank or payment provider, not from an internal refund approval;
- has its own evidence, deadline and dispute process;
- can occur after a refund, after settlement, or without any internal refund request;
- may reverse a confirmed payment and create a recovery obligation;
- is not governed by the refund status vocabulary (`REQUESTED` … `CONFIRMED`).

Treating it as a refund would conflate external provider action with internal authorization and would break the requirement that `RELEASED`/settlement finality is externally confirmed.

### 9.2 Options

| Option | Description | Consequence | Recommendation |
|---|---|---|---|
| A. Treat as a refund | Reuse refund tables/status | Loses provider origin, evidence and deadlines; may double-refund | Reject |
| B. Separate financial case + journal type | New `chargeback_cases` table, `CHARGEBACK` entry type, provider notification ingress, separate authority and evidence | Correct; more implementation; provider integration blocked | **Recommend** |
| C. Reuse `dispute_cases` with a `CHARGEBACK` type | Add a dispute type and reuse the case workflow | Less isolated; mixes customer disputes with provider reversals | Acceptable only if B is deemed too large |

### 9.3 Recommended model

**Lifecycle:** `RECEIVED → UNDER_REVIEW → ACCEPTED / REJECTED → REVERSED / CLOSED`.

**Authority:**

- `RECEIVED`/`UNDER_REVIEW`: ADMIN may record evidence and recommend.
- `ACCEPTED`/`REJECTED`: ADMIN within delegated authority for ordinary cases; SUPER_ADMIN for platform-funded or high-impact cases (Tier 2 under ESS-001F §15.9).
- MODERATOR may investigate and recommend only; no financial decision.
- AI may flag anomalies only; no decision.

**Accounting:**

- On `RECEIVED`, no ledger recognition; place a settlement eligibility hold on the affected escrow/payment.
- On `ACCEPTED`, recognize:
  - `DEBIT CHARGEBACK_RECEIVABLE_<currency>` (recovery from transporter/platform)
  - `CREDIT CHARGEBACK_CLEARING_<currency>` (provider deduction)
  - plus any commission reversal under D1.
- On `REJECTED`, release the hold; no ledger.
- A chargeback never retroactively reverses an `EXECUTED` settlement. Recovery is a separate obligation.

**Provider dependency:** the provider's chargeback notification contract, evidence format and deadlines are **BLOCKED EXTERNAL**. Stage B can implement the internal case and accounting model; provider automation is deferred.

**Settlement effect:** an open chargeback makes the affected amount ineligible for new settlement/release until resolved. It does not mutate an already-confirmed settlement.

---

## 10. Ledger Invariants and Auditability

### 10.1 Required invariants

| # | Invariant | Current | Stage B design |
|---|---|---|---|
| I1 | Every transaction has equal debit and credit totals | RPC-only | Deferred constraint trigger or validation function on `financial_ledger_entries` |
| I2 | Every row has one positive amount and one currency | Met | Keep checks |
| I3 | Every transaction reference is unique per financial event | Convention + unique pair | Canonical scheme; unique pair remains the DB guard |
| I4 | Idempotency across duplicate events and retries | Met in RPCs | Keep and extend to refund accounting |
| I5 | Immutable/auditable history | No grants; audit trigger | Keep; add explicit trigger preventing UPDATE/DELETE of financial columns |
| I6 | Reversal/adjustment relationship is explicit | Missing | Add `reversal_of_transaction_reference` and `adjustment_reason` |
| I7 | No duplicate recognition of the same event | Unique pair + existence checks | Add unique `ledger_transaction_reference` on refund |
| I8 | No recognition from an internal instruction | Met for settlement; refund has none | Recognition only on external confirmation |
| I9 | No false representation of external execution | Met | Keep; require provider evidence in the ledger row |
| I10 | Currency/amount consistency across legs | RPC-only | DB trigger + RPC asserts |
| I11 | No client-side financial writes | Met (no write grants) | Preserve; no new grants |
| I12 | Protected I-6/I-7 hashes unchanged | Met | Post-assert hashes in the new migration |

### 10.2 Database-level enforcement

The current design relies on each RPC to assert balance. A future RPC could omit the assertion. Stage B should add a **deferred constraint trigger** on `financial_ledger_entries` that, at transaction end, verifies for every touched `transaction_reference`:

```
SUM(amount WHERE debit_credit_type='DEBIT')
=
SUM(amount WHERE debit_credit_type='CREDIT')
```

and that at least one `DEBIT` and one `CREDIT` row exist. This is compatible with the existing `UNIQUE (transaction_reference, entry_sequence)` and does not require a chart of accounts.

If a full chart of accounts is rejected (D2 Option B), the trigger is the minimum acceptable enforcement.

### 10.3 Immutability

ESS-001F §7.3 and MOD-013 §4.4 require append-only entries, corrected only by adjustment entry. The current privilege model blocks direct writes, but a `SECURITY DEFINER` function could still update financial columns. Stage B should add a trigger that rejects changes to `amount`, `currency`, `source`, `destination`, `debit_credit_type`, `entry_type`, `transaction_reference` and `entry_sequence` after insert, allowing only `reconciliation_status`, `external_ledger_reference`, `updated_at`, `updated_by`, `version` and the new linkage/audit columns.

### 10.4 Audit fields

Every financial event must carry `correlation_id`, ledger reference, provider reference, escrow state, actor, timestamp and module origin (ESS-001F §13). The current tables carry most of these. Stage B must ensure:

- refund ledger rows carry the provider execution reference in `external_ledger_reference`;
- chargeback rows carry the provider case reference;
- adjustment rows carry `reversal_of_transaction_reference` and a reason;
- `accounting_recognized_at` and `accounting_status` are persisted, not only returned.

---

## 11. Exact LA Decision Register

The eight decisions below are the only ones this review could not derive from existing authority. Decisions that authority already resolves are listed separately in §11.9 and are not requests for reconfirmation.

### D1 — Refund commission treatment

**Existing behaviour:** commission = 5% of each settlement release, deducted from transporter payout; recognized at settlement confirmation; no reversal; no commission before settlement.

**Authority:** MOD-013 §4.7 (fee at booking/settlement; Admin config inside approved policy; fee model SUPER_ADMIN; no retroactive effect); ESS-001F §15.2; established model charges commission to transporter. No authority states refund reversal.

**Options:** A no reversal; B proportional reversal on the settled portion; C full reversal on full refund only; D fault-based conditional.

**Consequences:**
- A: simplest, but the platform retains commission on a reversed transport; may be commercially and reputationally indefensible.
- B: equitable and auditable; requires a contra-revenue journal and a deterministic allocation; does not change rates.
- C: discontinuous and unfair on partial refunds.
- D: commercially precise but requires adjudication rules not present in authority.

**Recommendation:** B. Reverse proportionally to the settled portion of the refund, capped at recognized commission, with no reversal for pre-settlement refunds. Use the allocation order in §6.5 (unsettled first, then LIFO settled releases).

**Exact LA decision required:** “Approve proportional commission reversal on the settled portion of a refund, calculated as recognized commission × (post-settlement refund ÷ total settled amount), rounded to 2dp, cumulative cap equal to recognized commission, with no reversal on pre-settlement refunds. Approve the allocation order in §6.5.”

### D2 — Ledger model and clearing accounts

**Existing behaviour:** transfer-mirror rows with free-text accounts; per-RPC balance assertions; no account registry; no DB balance trigger; no reversal linkage.

**Authority:** MOD-013 §4.4 (double-entry, immutable); ESS-001F §7.2/§7.3 (ledger structure, append-only, adjustment entry). Authority does not define a chart of accounts.

**Options:** A accept the mirror as-is; B accepted mirror + enforced invariants + canonical accounts + reversal linkage; C full chart of accounts.

**Consequences:**
- A: minimum change; preserves protected functions; but economic meaning remains weak and future RPCs could break balance.
- B: auditable, implementable forward-only, no protected-function rewrite; requires a trigger and a canonical account vocabulary; recommended.
- C: correct long-term but disproportionate; would require protected-function changes and historical rewrite; not authorized.

**Recommendation:** B. Accept the internal ledger as a non-custodial transfer mirror, not a chart of accounts. Define `DEBIT` = value leaves `source`, `CREDIT` = value enters `destination`. Add the canonical accounts in §7.3 and the balance trigger in §10.2. Do not introduce account types, journal headers or a full chart of accounts.

**Exact LA decision required:** “Accept the internal ledger as a non-custodial transfer mirror with the canonical account vocabulary in §7.3, the row semantics in §7.5, and a database-enforced per-transaction debit/credit balance plus reversal linkage. Reject a full chart of accounts for this workstream.”

### D3 — Refundable balance and reservation point

**Existing behaviour:** per-intent balance only; no escrow cap; no settlement deduction; reservation at authorization (authorized/awaiting/confirmed are counted).

**Authority:** MOD-013 §4.6 (refund object; funds remain locked during disputes); ESS-001F §6.2 (refund settlement for failed shipment reversal). Authority does not define partial/post-settlement balance.

**Options:** A keep per-intent; B escrow-level held balance net of settlements and reservations; C explicit reservation columns.

**Consequences:**
- A: demonstrably unsafe (1.5m vs 500k in dev); reject.
- B: safe, auditable, no new balance table; requires re-checking at authorize/prepare/confirm and updating settlement remaining.
- C: explicit but duplicates state and risks drift.

**Recommendation:** B. Define `refundable_balance` exactly as in §8.2; reserve at authorization; re-validate at prepare and confirm; lock the escrow row.

**Exact LA decision required:** “Approve the escrow-level refundable-balance definition in §8.2 (confirmed funding minus executed settlements, in-flight settlement obligations, confirmed refunds and authorized/awaiting refunds), with reservation at authorization and re-validation at prepare and confirm.”

### D4 — Partial refunds and cumulative limits

**Existing behaviour:** `PARTIAL` allowed; cumulative per-intent; `FULL` equals remaining; no allocation order; no minimum; no count limit.

**Authority:** MOD-013 §4.6 defines `FULL / PARTIAL / SPLIT_SETTLEMENT` but no cumulative rule. ESS-001F §6.2 treats refund settlement as a failed-shipment reversal.

**Options:** A cumulative partials with deterministic allocation and escrow cap; B fixed minimum/maximum count; C no partial refunds.

**Consequences:**
- A: flexible and auditable; requires the allocation order and rounding rule.
- B: operationally simpler but arbitrary and not grounded in authority.
- C: conflicts with the defined `PARTIAL` type.

**Recommendation:** A, with the rules in §8.4 and the allocation order in §6.5.

**Exact LA decision required:** “Approve cumulative partial refunds against the escrow-level refundable balance, allocated to the un-settled held balance first and only the excess to settled amounts, with a FULL refund equal to the remaining balance at authorization and no negative balance.”

### D5 — Chargebacks and reversals

**Existing behaviour:** none.

**Authority:** no specification defines chargebacks. ESS-001F §9 covers fraud detection; MOD-013 §4.6 covers refunds; neither covers provider chargebacks.

**Options:** A treat as refund; B separate financial case + `CHARGEBACK` journal type + provider ingress; C reuse `dispute_cases` with a `CHARGEBACK` type.

**Consequences:**
- A: loses provider origin/evidence/deadlines; risks double-refund; reject.
- B: correct separation; more schema/workflow; provider integration blocked externally; recommended.
- C: less isolated; mixes customer disputes with provider reversals.

**Recommendation:** B. Implement the internal case and accounting model now; defer provider automation as BLOCKED EXTERNAL.

**Exact LA decision required:** “Approve chargebacks as a separate financial case lifecycle with a distinct `CHARGEBACK` journal type, provider-driven notification path, evidence workflow and settlement-eligibility hold. A chargeback does not automatically reverse a confirmed settlement; platform-funded chargebacks require SUPER_ADMIN Tier 2 approval.”

### D6 — Post-settlement refunds

**Existing behaviour:** no distinction; a refund can be authorized after settlement based on the payment intent; no recovery mechanism; no settlement link.

**Authority:** ESS-001F §6.3 (settlement never without bank confirmation; idempotent); §15.9 Tier 2 (platform-funded refund/credit is SUPER_ADMIN); MOD-013 §5.4/§7.2 (bank is sole execution authority; no internal override of bank state). Authority does not define post-settlement refund recovery.

**Options:** A disallow post-settlement refunds; B allow only from held balance; post-settlement portion becomes a recovery obligation, platform-funded requires SUPER_ADMIN, no clawback without a set-off rule; C automatic clawback from future payouts.

**Consequences:**
- A: may violate dispute/consumer outcomes and cannot represent a valid refund.
- B: preserves settlement finality and no-custody; requires a receivable and a recovery process; recommended.
- C: requires a contractual set-off rule and could harm transporters; not authorized.

**Recommendation:** B. A refund draws only on the held balance. Amounts already settled are not reversed; they become a transporter receivable. Platform-funded recovery requires SUPER_ADMIN Tier 2 approval. No automatic clawback.

**Exact LA decision required:** “Approve that refunds draw only on the escrow held balance; already-settled amounts are not reversed and become a separate recovery obligation; platform-funded post-settlement refunds require SUPER_ADMIN Tier 2 approval; no automatic clawback from future payouts without a separate authorized set-off rule.”

### D7 — Refund effect on escrow and payment-intent status

**Existing behaviour:** on refund `CONFIRMED`, no escrow change and no payment-intent change. A fully refunded escrow can remain `FUNDS_LOCKED`/`RELEASED`, and settlement can still release the original amount because the remaining calculation ignores refunds.

**Authority:** MOD-005 §4.1 escrow states (`PENDING_CREATION`, `FUNDS_INITIATED`, `FUNDS_LOCKED`, `PARTIAL_RELEASE`, `FINAL_RELEASE`, `DISPUTE_HOLD`, `ESCROW_CLOSED`); MOD-005 §4.2 payment statuses include `REFUNDED`; MOD-013 §4.1 states `CREATED/FUNDED/LOCKED/PARTIAL_RELEASED/FULLY_RELEASED/DISPUTED/CLOSED`. No escrow `REFUNDED` state exists.

**Options:** A no state change (track only in ledger); B full refund sets intent `REFUNDED` and escrow `ESCROW_CLOSED` via the refund confirmation path; partial leaves intent `CONFIRMED` and escrow state unchanged but reduces balances; C add new escrow states.

**Consequences:**
- A: inconsistent; settlement can over-release; reject.
- B: uses the specified states; requires a dedicated internal path (not participant `advance_escrow_state`); recommended.
- C: conflicts with the authoritative state vocabulary.

**Recommendation:** B. Do not add new escrow states. Full refund: intent `REFUNDED`, escrow `ESCROW_CLOSED` when no other obligations remain. Partial: intent stays `CONFIRMED`, escrow state unchanged, balances reduced.

**Exact LA decision required:** “Approve that a fully refunded payment intent becomes `REFUNDED` and, when the entire escrow is refunded with no other obligations, the escrow moves to `ESCROW_CLOSED` only through the refund confirmation path; partial refunds leave the intent `CONFIRMED` and the escrow state unchanged while reducing the releasable/refundable balances. Do not add new escrow state values.”

### D8 — Dispute `SPLIT_SETTLEMENT` allocation

**Existing behaviour:** `resolve_dispute_financial_outcome` records `SPLIT_SETTLEMENT` as text; no shipper/transporter amounts; the split is implicit in the refund amount and the remaining settlement.

**Authority:** MOD-013 §4.6 requires a refund instruction with `SPLIT_SETTLEMENT`; MOD-005 §4.4 requires auditable dispute actions. Neither defines allocation amounts.

**Options:** A derive the split from the refund amount and remaining balance; B require explicit shipper refund and transporter release amounts at resolution.

**Consequences:**
- A: simple but not auditable; a later refund/settlement can diverge from the decision.
- B: auditable; requires two amount fields (or a decision record) and a consistency check; recommended.

**Recommendation:** B. A `SPLIT_SETTLEMENT` decision must record the shipper refund amount and transporter release amount, summing to the held balance, before any refund or settlement instrument is raised.

**Exact LA decision required:** “Approve that a `SPLIT_SETTLEMENT` decision records explicit shipper refund and transporter release amounts, summing to the held balance, and that any subsequent refund and settlement must match those amounts.”

### 11.9 Decisions resolved by existing authority (no LA choice)

These are recorded to close the task’s decision table without asking the LA to reconfirm established rules.

| Topic | Resolution | Authority |
|---|---|---|
| Accounting recognition event | External provider confirmation only; atomic with status change; no recognition on request/authorize/prepare/submit/accept | ESS-001F §2.3, §6.3, §7.1; MOD-013 §7.2, §5.5 |
| Reconciliation scope | All financial events (payments, settlements, refunds, fees, reversals, chargebacks if approved); daily/zero-tolerance per spec; mismatches flag and require manual review, never auto-correct | ESS-001F §8.1–§8.3; MOD-013 §7.4; MOD-005 §7.6 |
| Reversals/adjustments | Append only; correct via a new adjustment entry linked to the original; never mutate history | ESS-001F §7.3; MOD-013 §4.4 |
| Idempotency | Unique transaction reference/sequence; duplicate confirmation returns idempotently; no second recognition | ESS-001F §6.3; MOD-013 §4.4 |
| No custody / no Safe Pay | Internal ledger is a mirror; no platform custody, no bank-like operator, no funds held | ESS-001F §2.1–§2.4, §5.1; MOD-013 §5.1, §7.8 |
| AI authority | Advisory only; no execution, approval, ledger mutation or simulated success | ESS-001F §10; MOD-013 §7.7 |
| MODERATOR authority | Investigate/recommend only; no financial approval or execution | ESS-001F §15.6; MOD-013 §4.3/§4.6 |
| Provider processing fees | Out of scope until a provider contract defines them; do not invent | BLOCKED EXTERNAL |

### 11.10 Decision summary

| ID | Decision | Recommendation | Status |
|---|---|---|---|
| D1 | Commission reversal | Proportional on settled portion; no pre-settlement reversal | PENDING LA |
| D2 | Ledger model | Accept transfer mirror + canonical accounts + balance trigger | PENDING LA |
| D3 | Refundable balance | Escrow-level, net of settlements and reservations | PENDING LA |
| D4 | Partial refunds | Cumulative, deterministic allocation, no negative balance | PENDING LA |
| D5 | Chargebacks | Separate case + `CHARGEBACK` journal; no auto-reversal | PENDING LA |
| D6 | Post-settlement refunds | Held balance only; recovery obligation; SUPER_ADMIN if platform-funded | PENDING LA |
| D7 | Refund status effects | Full → intent `REFUNDED`, escrow `ESCROW_CLOSED`; partial unchanged | PENDING LA |
| D8 | Dispute split | Explicit shipper/transporter amounts required | PENDING LA |

---

## 12. Recommended Accounting Architecture

### 12.1 Event-to-journal matrix

| Event | Trigger / authority | Journal | Recognition | Status effects |
|---|---|---|---|---|
| Payment confirmed | Provider webhook; service_role | `TXN-PAY-<intent>`: `PAYMENT` pair | At confirmation | Intent `CONFIRMED`; escrow `FUNDS_LOCKED` |
| Settlement instruction issued | `execute_settlement` | `TXN-STL-INSTR-<settlement>`: `FEE` + `SETTLEMENT` pairs, `PENDING` | Not recognized | Settlement `APPROVED` with instruction ref; escrow `RELEASE_ELIGIBLE` |
| Settlement externally confirmed | Provider webhook; service_role | Existing instruction rows → `ALIGNED` + external ref | At confirmation | Settlement `EXECUTED`; escrow `RELEASED`/`PARTIAL_RELEASE` |
| Refund requested | Participant/Admin | None | None | `REQUESTED` |
| Refund authorized | Admin/SUPER_ADMIN | None | None | `AUTHORIZED`; reserve balance |
| Refund prepared/submitted/accepted | Admin then service_role | None | None | `PREPARED/SUBMITTED/ACCEPTED`; refund `AWAITING_EXTERNAL_CONFIRMATION` only on `ACCEPTED` |
| Refund externally confirmed | Provider webhook; service_role | `TXN-REFUND-<refund>`: `REFUND` pair; optional commission reversal | At confirmation, atomic | Refund `CONFIRMED`; `accounting_status='RECOGNIZED'`; full refund effects per D7 |
| Refund failed/rejected | Provider or operator | None | `NOT_APPLICABLE` | Instruction `FAILED`; refund `AUTHORIZED` or `REJECTED`; reservation handling |
| Dispute hold | Admin/SUPER_ADMIN | None | None | Escrow `DISPUTE_HOLD` |
| Dispute resolution | Admin/SUPER_ADMIN | None | None | Outcome recorded; instrument still required |
| Chargeback received | Provider notification | `TXN-CB-<case>`: `CHARGEBACK` pair on acceptance | At acceptance | Case lifecycle; settlement hold |
| Adjustment | Governed correction | `TXN-ADJ-<id>`: `ADJUSTMENT` pair with `reversal_of` | At approval | Original unchanged; adjustment linked |
| Reconciliation | On-demand/scheduled | None | None | `reconciliation_status` updates only |

### 12.2 Escrow balance identity

For every escrow, at any point:

```
escrow.amount
  = executed settlements
  + in-flight settlement instructions
  + confirmed refunds
  + reserved refunds
  + held balance
```

The held balance is the only amount eligible for a new refund or settlement. Stage B must enforce this identity in the refund and settlement paths, and reconciliation must report any divergence as `MISMATCH_DETECTED`.

### 12.3 RPC boundaries

| RPC | Caller | Responsibility |
|---|---|---|
| `confirm_payment_via_webhook` | service_role | Unchanged protected function |
| `create_settlement_request` | authenticated participant/ADMIN | Unchanged except any balance checks if needed |
| `approve_settlement` | ADMIN/SUPER_ADMIN | Unchanged protected function |
| `execute_settlement` | shipper/ADMIN/SUPER_ADMIN | Update remaining calculation to subtract refunds; persist authoritative amount |
| `confirm_settlement_via_webhook` | service_role | Add refund-aware balance assertion; otherwise unchanged |
| `create_refund_request` | participant/ADMIN/SUPER_ADMIN | Escrow-level refundable balance check |
| `authorize_refund_request` | ADMIN/SUPER_ADMIN | Escrow-level balance check + reservation |
| `prepare_refund_instruction` | ADMIN/SUPER_ADMIN | Re-validate balance; create instruction |
| `submit_refund_execution` | service_role | Unchanged externally; state only |
| `confirm_refund_via_webhook` | service_role | Atomic accounting recognition; full-refund status effects |
| `recover_refund_instruction` | service_role | Unchanged; release/requeue rules per D3 |
| `recover_failed_settlement_instruction` | SUPER_ADMIN | Unchanged |
| `reconcile_escrow_financials` (new, optional) | service_role/ADMIN | Read-only reconciliation RPC or service query |
| chargeback RPCs (new, if D5) | service_role ingress + ADMIN/SUPER_ADMIN decisions | Case lifecycle and accounting |

### 12.4 No client-side financial writes

The current no-write-grant posture must remain. Stage B adds no INSERT/UPDATE/DELETE grants to `anon`, `authenticated` or `service_role`. All writes remain through `SECURITY DEFINER` RPCs with pinned `search_path`.

---

## 13. Proposed Migration, RPC and Service Changes (Stage B, after approval)

### 13.1 Migration sequence (forward-only; do not replay 091–095)

| Migration | Purpose | Depends on |
|---|---|---|
| `096_i7_ws2_ledger_accounting_foundation.sql` | Add nullable ledger linkage/audit columns; extend `entry_type` if D5; add balance/immutability triggers; add refund accounting columns; add `settlement_request.authoritative_amount` or equivalent | D2, D5, D7 |
| `097_i7_ws2_refund_accounting.sql` | Re-create `create_refund_request`, `authorize_refund_request`, `prepare_refund_instruction`, `confirm_refund_via_webhook` with escrow-level balance, atomic recognition, full-refund effects; update `execute_settlement` remaining; update `advance_escrow_state` close guard if needed | D1, D3, D4, D6, D7 |
| `098_i7_ws2_chargeback.sql` (conditional) | `chargeback_cases`, RLS, grants (none to clients), RPCs, journal type | D5 |
| `099_i7_ws2_dispute_split.sql` (conditional) | Explicit split amounts and consistency checks | D8 |
| `100_i7_ws2_protected_hash_assert.sql` | Post-assert the eight protected hashes and the new refund hash | All |

Each migration must be idempotent where practical, use `IF NOT EXISTS`/`DROP ... IF EXISTS`, and include a rollback note in the header (not an automatic rollback). No `091–095` replay.

### 13.2 Schema changes (minimum)

**`financial_ledger_entries`:**

- `reversal_of_transaction_reference VARCHAR(100) NULL`
- `adjustment_reason TEXT NULL`
- `external_evidence_type VARCHAR(40) NULL` (`PROVIDER_WEBHOOK`, `BANK_STATEMENT`, `PROVIDER_STATEMENT`, `MANUAL_REVIEW`)
- optional `account_code VARCHAR(80) NULL` if D2 chooses the canonical account registry (recommended only if it can be populated by a trigger without changing protected functions)

**`refund_instructions`:**

- `accounting_status VARCHAR(20) NOT NULL DEFAULT 'DEFERRED'` with check
- `accounting_recognized_at TIMESTAMPTZ NULL`
- `ledger_transaction_reference VARCHAR(100) NULL`
- `settlement_request_id UUID NULL REFERENCES financial_schema.settlement_requests(id)`
- index on `ledger_transaction_reference`

**`settlement_requests`:**

- `authoritative_amount DECIMAL(12,2) NULL` (the amount actually instructed/released; fixes the `FULL` reconciliation divergence)

**`chargeback_cases` (if D5):**

- `id`, `case_reference`, `provider`, `provider_case_reference`, `payment_intent_id`, `escrow_id`, `amount`, `currency`, `status`, `reason_code`, `evidence_references`, `decision`, `decision_by`, `decision_at`, `resolution_summary`, `correlation_id`, audit columns, `is_deleted`, `version`.
- RLS: ADMIN/SUPER_ADMIN read; counterparties may see their own case summary; MODERATOR read-only if authorized; no client writes.

### 13.3 RPC changes (behavioural)

1. **`confirm_refund_via_webhook`** — same signature; inside the same transaction:
   - validations already present;
   - write `TXN-REFUND-<refund_id>` two-row `REFUND` pair;
   - set `accounting_status='RECOGNIZED'`, `accounting_recognized_at`, `ledger_transaction_reference`;
   - if post-settlement, write the commission reversal per D1;
   - if full refund, set intent `REFUNDED` and escrow `ESCROW_CLOSED` per D7;
   - if the ledger write fails, raise and roll back the confirmation.
2. **`create_refund_request` / `authorize_refund_request` / `prepare_refund_instruction`** — replace the per-intent balance with the escrow-level balance in §8.2; keep signatures and idempotency; lock the escrow row.
3. **`execute_settlement`** — subtract confirmed and reserved refunds from the releasable amount; persist `authoritative_amount`; keep the existing `funds_moved=false` and contract checks.
4. **`confirm_settlement_via_webhook`** — add a refund-aware balance assertion if the settlement amount plus refunds could exceed the escrow; do not weaken existing checks.
5. **`advance_escrow_state`** — extend the `ESCROW_CLOSED` guard to include outstanding refund obligations and pending refund ledger entries; keep the postgres-only ACL.
6. **Chargeback RPCs** — service_role ingress for provider events; ADMIN/SUPER_ADMIN decisions; no client writes.
7. **No change** to the eight protected functions.

### 13.4 Service and route changes

- `reconciliation-service.ts`: add refunds, fee reversals, chargebacks (if approved) and the escrow balance identity; distinguish `CONFIRMED` vs `RECOGNIZED`; report `MISMATCH_DETECTED` on any divergence; never auto-correct.
- `/api/reconciliation/[escrowId]`: fetch refunds and refund ledger entries; keep participant scoping; fail closed on query errors.
- `/api/webhooks/refunds`: surface `accounting_status`/`accounting_recognized` (already partially present); no client-triggered recognition.
- `/api/refunds/**`: add `accountingStatus` to read models; do not expose submit.
- `/api/chargebacks/**` (if D5): provider ingress + admin decision routes; no financial write from the client.
- `ledger-entry-service.ts`: add refund/chargeback/reversal pair builders with canonical references.
- RBAC: no new client refund-submit permission; chargeback decisions ADMIN/SUPER_ADMIN with SUPER_ADMIN for platform-funded; MODERATOR excluded.
- Types: update the shared financial types and any generated Supabase types if the project uses them.

### 13.5 Test changes

- Add `web/src/__tests__/i7-ws2-accounting.test.ts` for static and behavioural guards.
- Add `web/src/modules/mod-013-financial-infrastructure/__tests__/refund-accounting.test.ts`.
- Extend `ledger-and-reconciliation.test.ts`, `settlement-flow.test.ts` and `i7-4-2-refund-execution.test.ts`.
- Add rolled-back SQL probes for over-refund, post-settlement refund, fee reversal, duplicate confirmation and reconciliation mismatch.

### 13.6 Rollout sequence

1. LA approves D1–D8 (or records modifications).
2. Apply `096` to dev; verify schema/ACL/hash.
3. Apply `097`; verify refund accounting and settlement remaining.
4. Apply `098`/`099` only if approved; otherwise record as deferred.
5. Apply `100`; verify protected hashes.
6. Update services/routes/tests.
7. Run the full verification suite and record evidence.
8. Write the Stage B completion report.

---

## 14. Test and Acceptance Plan

### 14.1 Database probes (rolled-back transactions only)

| # | Scenario | Expected |
|---|---|---|
| 1 | Confirm a payment; inspect ledger | Exactly 2 `TXN-PAY-<id>` rows; balanced; `ALIGNED` |
| 2 | Execute a settlement; inspect ledger | `FEE` + `SETTLEMENT` rows `PENDING`; `funds_moved=false`; `authoritative_amount` recorded |
| 3 | Confirm the settlement; inspect ledger | All instruction rows `ALIGNED` with external ref; settlement `EXECUTED`; escrow `RELEASED`/`PARTIAL_RELEASE` |
| 4 | Full refund before settlement; confirm | 2 `TXN-REFUND-<id>` rows; `accounting_status='RECOGNIZED'`; intent `REFUNDED`; escrow `ESCROW_CLOSED`; no fee reversal |
| 5 | Partial refund before settlement; confirm | Ledger pair for the partial amount; intent `CONFIRMED`; escrow state unchanged; remaining balance reduced |
| 6 | Second partial refund; cumulative cap | Allowed up to the remaining balance; one byte over is rejected |
| 7 | Over-refund attempt (multi-intent legacy fixture) | Rejected at create/authorize; no refund row |
| 8 | Refund after full settlement | Rejected unless D6 recovery path is used; no retroactive settlement reversal |
| 9 | Post-settlement refund under D6 | Recovery journal; commission reversal; SUPER_ADMIN approval if platform-funded |
| 10 | Duplicate refund confirmation | Idempotent; no second ledger pair; same provider ref |
| 11 | Refund confirmation with wrong amount/currency/recipient | Rejected; refund not `CONFIRMED`; no ledger |
| 12 | Refund provider failure | Instruction `FAILED`; refund `AUTHORIZED`; no ledger; recoverable within cap |
| 13 | Retry exhaustion | Governed terminal state; reservation release recorded; no phantom refund |
| 14 | Settlement after a confirmed refund | Release amount reduced by the refund; cannot over-release |
| 15 | Reconciliation with valid data | `ALIGNED`; refunds included; balances match |
| 16 | Reconciliation with a broken ledger pair | `MISMATCH_DETECTED`; no auto-correction |
| 17 | Chargeback (if D5) | Case lifecycle; hold; accounting only on acceptance; no auto-reversal |
| 18 | Dispute `SPLIT_SETTLEMENT` (if D8) | Explicit amounts required; refund/settlement must match |
| 19 | Protected function hashes | All eight unchanged |
| 20 | ACL/RLS | No write grants; MODERATOR denied; service_role boundaries intact |

### 14.2 Application tests

- Full and partial refund flows through the service/route layer.
- Refund before and after settlement.
- Failed and rejected execution.
- Dispute-related refunds and split settlement.
- Chargeback representation (if approved).
- Reconciliation of confirmed, pending and failed events.
- Authorization/error handling: MODERATOR, participant, ADMIN, SUPER_ADMIN, service_role.
- Idempotency and duplicate webhooks.

### 14.3 Regression commands

Run from `web/`:

```
npx vitest run src/__tests__/i7-ws2-accounting.test.ts \
  src/modules/mod-013-financial-infrastructure/__tests__/refund-accounting.test.ts \
  src/modules/mod-013-financial-infrastructure/__tests__/ledger-and-reconciliation.test.ts \
  src/modules/mod-013-financial-infrastructure/__tests__/settlement-flow.test.ts \
  src/__tests__/i7-4-2-refund-execution.test.ts
npm run test
npx tsc --noEmit
npm run build
npx eslint <changed files>
```

Record exact exit codes and test counts. Do not claim a pass without the command output.

### 14.4 Acceptance criteria

| Area | Criterion |
|---|---|
| Refund accounting | A confirmed refund produces a balanced ledger pair atomically; no ledger on request/authorize/prepare/submit/accept |
| Refundable balance | No refund can exceed the escrow-level held balance; over-refund attempts fail at the DB |
| Commission | Reversal matches the approved rule; cumulative reversals never exceed recognized commission |
| Clearing | Every refund/reversal uses canonical accounts; every transaction is balanced |
| Chargebacks | If approved, a separate lifecycle and journal exist; no auto-reversal of confirmed settlement |
| Post-settlement | No retroactive settlement reversal; recovery is a separate obligation |
| Reconciliation | Refunds, fees and reversals are included; mismatches are reported, not corrected |
| Security | No new write grants; MODERATOR excluded; protected hashes unchanged |
| Regression | Focused tests, full Vitest, `tsc`, build and lint pass with recorded evidence |

---

## 15. Unresolved Dependencies and Explicit Exclusions

### 15.1 PENDING LA

The eight decisions in §11: D1 commission reversal; D2 ledger model; D3 refundable balance; D4 partial refunds; D5 chargebacks; D6 post-settlement refunds; D7 refund status effects; D8 dispute split allocation.

No policy-dependent code or migration may be written before these are resolved. Independent technical work that does not assume a rule (schema inspection, test scaffolding, account vocabulary preparation) may continue.

### 15.2 BLOCKED EXTERNAL

- **Provider activation:** M-Pesa portal unavailable; e-Mola/mKesh contracts unverified; bank/card refund contracts unknown. No real provider call, credential or endpoint is available.
- **Chargeback provider data:** notification contract, evidence format and deadlines are not available.
- **Provider processing fees:** no contract defines `PAYMENT_PROCESSING` or `CURRENCY_CONVERSION` fees; do not invent them.
- **Bank statements / external ledger evidence:** production reconciliation against bank records is not possible in the development environment.
- **Operational scheduler:** recovery and reconciliation scheduling are not active in dev; RPCs are callable but activation is a deployment/ops decision.

### 15.3 Explicit exclusions

- No production database change or deployment.
- No real money, provider call or financial transaction.
- No credential or secret change.
- No commit, push, reset, clean, stash, checkout or history rewrite.
- No change to the approved commission rate or fee policy.
- No custody, Safe Pay or bank-like escrow operator model.
- No Escrow Intervention Request (EIR) implementation; it is a separate governed object (ESS-001F §15.7–§15.10).
- No scheduled batch reconciliation implementation unless separately authorized.
- No unrelated refactoring, roadmap change or UI redesign.
- No rewrite of applied migration history `091–095`.

### 15.4 Assumptions and evidence limitations

- The live development database is the MCP-connected project; prior reports identify it as `cvdggspiudmudbbdkjrc`. This report relies on the live catalog and function bodies read through that connection.
- No local `PROMPT 0 v1.3` file was found; authority is taken from ESS-001F/MOD-013 quotations. If the LA holds a different PROMPT 0 version, the permission references should be re-checked before Stage B.
- Development data is legacy/seeded and is not acceptance evidence. Stage B must use fresh fixtures and rolled-back transactions.
- The current ledger is a mirror, not a bank ledger; all accounting accounts are logical labels.

### 15.5 Final Git status expectation

Stage A created this document only. No source, migration, database or configuration change was made. Stage B will report the exact `git status`, changed files and migration versions, and will not commit or push without separate authorization.

---

## 16. Requested LA Action

To authorize Stage B, the LA should record one of the following:

1. **Approve all recommendations** — D1 Option B; D2 Option B; D3 Option B; D4 Option A; D5 Option B; D6 Option B; D7 Option B; D8 Option B.
2. **Approve with modifications** — state the decision ID and the modified rule.
3. **Defer a decision** — state which decision is deferred; Stage B will implement only the independent parts and will leave the deferred accounting path unimplemented.

No Stage B implementation will begin until this register is resolved. The objective remains to finish NexCargo's financial accounting correctly, not to add process.

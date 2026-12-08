# I-7 Workstream 2 — Accounting Completion Report (Stage B)

- Status: **Stage B implemented and verified in the development environment**
- Date: 2026-12-04
- Environment: dev repository `G:\NexCargo\nexcargov2` and dev Supabase project only
- Baseline commit: `37a755f313648ed28bd72b75e9de85b594c10dd6` (`origin/main...HEAD = 0 1`)
- Commits created: **none** (all work remains uncommitted; existing uncommitted work preserved)
- Overall I-7 status: **not declared complete**. This report covers Workstream 2 Stage B only.

---

## 1. Scope, authority and constraints

This stage implements the accounting model approved in the Stage A report
`docs/implementations/i7-workstream-2-accounting-decision-and-design-report.md`,
covering:

- escrow-level availability and refundable balance (W2.1);
- canonical ledger references, append-only controls and the conservation invariant (W2.2);
- refund recognition with proportional transporter commission reversal (W2.3);
- post-settlement recovery obligations and evidenced recovery receipts (W2.4);
- a chargeback lifecycle separate from settlements and refunds (W2.5);
- explicit dispute split allocations and reconciliation (W2.6).

Constraints observed:

- Dev repo and dev Supabase project only; no production access.
- No real provider calls, no provider credentials, no deploy, no commit or push.
- No destructive database reset, truncate, reseed or git history rewrite.
- Existing dev financial history preserved (6 historical ledger rows before and after).
- Forward-only migrations; applied `091–095` were not replayed or rewritten.
- Eight protected I-6/I-7 function hashes preserved.
- No financial policy was invented beyond approved decisions D1–D8.

---

## 2. Approved decisions D1–D8 as implemented

| ID | Approved decision | Implementation |
|----|-------------------|----------------|
| D1 | Proportional transporter commission reversal on refunds | `confirm_refund_via_webhook` computes cumulative commission reversal capped at recognized commission; `commission_reversal_amount` stored per refund |
| D2 | Minimal transfer-mirror ledger entries | Each recognized movement writes one DEBIT + one CREDIT row of equal amount under a single `transaction_reference`; no chart-of-accounts expansion |
| D3 | Escrow-level refundable balance | `escrow_financial_position()` derives available/refundable balances per escrow; `create_refund_request`/`authorize_refund_request` reserve against it |
| D4 | Cumulative partial refunds | Confirmed refunds are summed cumulatively; `confirmed_funding` stays historical, `REFUNDED` intents still count as funding |
| D5 | Separate chargeback lifecycle | New `chargeback_cases` table and `ingest_chargeback` / `decide_chargeback`; chargeback outflow is never modelled as a settlement reversal |
| D6 | Post-settlement recovery obligations | New `recovery_obligations` / `recovery_receipts`; recovery is an external receivable recognized separately from refund confirmation |
| D7 | Distinct full/partial refund escrow effects | Authorization splits `funded_refund_amount` vs `recovery_refund_amount`; full refunds release the escrow, partial refunds do not |
| D8 | Explicit dispute split allocations | `resolve_dispute_financial_outcome` now takes `p_refund_amount` and `p_settlement_amount`, validates reconciliation, and records them on the dispute |

---

## 3. Mandatory refinements

### A. Financial conservation invariant

The invariant enforced and probed is:

```
confirmed_funding
  = confirmed_settlements
  + confirmed_refunds_funded
  + reserved_settlements
  + reserved_refunds_funded
  + chargeback_open
  + chargeback_accepted
  + held_balance
```

- `confirmed_funding = LEAST(escrow.amount, SUM(intents in CONFIRMED or REFUNDED))`.
- `confirmed_settlements = SUM(COALESCE(authoritative_amount, settlement_amount))` for `EXECUTED`.
- `reserved_settlements` covers `APPROVED` settlements excluding the one being executed.
- `confirmed_refunds_funded` / `reserved_refunds_funded` use the funded portion only; the recovery portion is an external receivable and does not reduce escrow value twice.
- Chargeback open/accepted amounts are subtracted from held value exactly once.
- `escrow_financial_position()` is the enforcement authority; the reconciliation service mirrors it and reports `CONSERVATION_MISMATCH` when the identity or component totals diverge.

### B. Transfer-mirror debit/credit semantics

The WS2 model does **not** assume conventional double-entry account chains. Each
`transaction_reference` is a single mirrored transfer: one DEBIT and one CREDIT of the
same amount with the same source and destination. The pair proves conservation and ties
the movement to external evidence; it is not an account-balance calculation. This is
documented in `ledger-entry-service.ts` and mirrored by the SQL in migrations 098/099.
The balance trigger enforces equal DEBIT/CREDIT totals per reference, not account nets.

### C. Separation of refund confirmation, recovery recognition and actual recovery

- Refund confirmation (`confirm_refund_via_webhook`) recognizes the refund accounting
  atomically: funded escrow outflow, commission reversal, and recovery obligation.
- Recovery recognition creates an obligation; it does **not** move funds.
- Actual recovery is only recorded by `record_recovery_receipt` from trusted external
  evidence, and it is never deducted from a future transporter payout automatically.
- Provider failure records no accounting and creates no recovery obligation.

---

## 4. Implementation inventory

### Migrations (applied to dev, recorded in `supabase_migrations.schema_migrations`)

| Version | File | Lines |
|---------|------|-------|
| 20261204100001 | `096_i7_ws2_accounting_foundation.sql` | 446 |
| 20261204100002 | `097_i7_ws2_escrow_availability.sql` | 1020 |
| 20261204100003 | `098_i7_ws2_refund_accounting.sql` | 557 |
| 20261204100004 | `099_i7_ws2_chargeback_dispute.sql` | 562 |
| 20261204100005 | `100_i7_ws2_protected_hash_assert.sql` | 73 |
| 20261204100006 | `101_i7_ws2_funding_status_repair.sql` | 165 |
| 20261204100007 | `102_i7_ws2_refund_closure_guard.sql` | 418 |
| 20261204100008 | `103_i7_ws2_overfunding_detection.sql` | 169 |

Key schema objects:

- `financial_ledger_entries`: `reversal_of_transaction_reference`, `adjustment_reason`,
  `external_evidence_type`; widened `entry_type`; deferred balance trigger
  `trg_financial_ledger_entries_balanced`; immutability trigger
  `trg_financial_ledger_entries_immutable`.
- `refund_instructions`: `accounting_status`, `accounting_recognized_at`,
  `ledger_transaction_reference`, `settlement_request_id`, `funded_refund_amount`,
  `commission_reversal_amount`, `recovery_refund_amount`.
- `settlement_requests`: `authoritative_amount`.
- `dispute_cases`: `resolution_refund_amount`, `resolution_settlement_amount`.
- New tables: `recovery_obligations`, `recovery_receipts`, `chargeback_cases`, all with
  RLS enabled, SELECT-only client grants and financial audit triggers.

### Application code

| File | Change |
|------|--------|
| `web/src/modules/mod-013-financial-infrastructure/domain/services/reconciliation-service.ts` | `buildEscrowPosition()`; WS2 refund/recovery/chargeback reconciliation; conservation reporting; historical funding |
| `web/src/modules/mod-013-financial-infrastructure/domain/services/ledger-entry-service.ts` | Transfer-mirror builders: `createRefundLedgerPairs`, `createRecoveryReceiptPair`, `createChargebackPair`; widened `entryType` |
| `web/src/app/api/reconciliation/[escrowId]/route.ts` | Fetches refunds, recovery obligations/receipts and chargebacks; builds canonical WS2 references and position |
| `web/src/app/api/disputes/[id]/resolution/route.ts` | Accepts and validates `refundAmount`/`settlementAmount`; passes both to the 6-arg RPC; reports allocation-driven instruction requirements |
| `web/src/app/api/webhooks/refunds/route.ts` | Reports recognition split and recovery fields returned by the authoritative RPC |
| `web/src/modules/mod-013-financial-infrastructure/__tests__/ws2-accounting-reconciliation.test.ts` | 8 new WS2 unit tests |
| `web/src/__tests__/i7-fin-01-release-finality.test.ts` | Updated decision-only assertion to the allocation-driven response shape |

No new client write grants were added. Recovery receipts and chargeback ingestion are
reachable only through service-role RPCs; dispute decisions remain `authenticated`
RPCs with in-database ADMIN/SUPER_ADMIN enforcement.

---

## 5. Workstream acceptance mapping

### W2.1 Escrow-level availability

- `escrow_financial_position(p_escrow_id, p_exclude_settlement_id)` returns funding,
  confirmed/reserved settlements, confirmed/reserved funded refunds, recovery
  outstanding, chargeback open/accepted, held and refundable balances.
- `create_refund_request` and `authorize_refund_request` reject amounts above the
  escrow-level refundable balance and reserve the funded portion.
- Verification: probe E showed a 300.00 refund reservation reduced a subsequent
  settlement release from 1000.00 to 700.00; probe B showed remaining refundable
  value after each partial refund.

### W2.2 Canonical ledger and conservation controls

- Canonical references: `TXN-PAY-<intent>`, `TXN-STL-INSTR-<settlement>`,
  `TXN-REFUND-<refund>`, `TXN-REFUND-RECOVERY-<refund>`, `TXN-REFUND-FEE-<refund>`,
  `TXN-RCV-<receipt>`, `TXN-CB-<chargeback>`.
- Deferred constraint trigger rejects any unbalanced transaction reference; immutability
  trigger rejects financial-column updates; only `reconciliation_status` may change.
- Verification: probe A rejected `PROBE-UNBALANCED-1` (debit 10.00 vs credit 9.00) with
  `LEDGER_TRANSACTION_UNBALANCED`, rejected financial updates with `LEDGER_APPEND_ONLY`,
  allowed reconciliation updates, and accepted balanced pairs.

### W2.3 Refund accounting and proportional commission reversal

- On confirmation the RPC computes `funded = LEAST(amount, held_balance)` at
  authorization time, then cumulative post-settlement ratio:
  `C = min(post_settlement_total, recognized_commission_margin)`,
  `recovery = post - C`, `amount = funded + C + recovery`.
- Accounting is atomic and idempotent; provider failure records nothing.
- Verification: probe B (700 partial + 300 full) produced funded 600/0,
  commission 5/15 (cumulative 20 = recognized commission), recovery 95/285,
  outstanding recovery 380, and net-zero ledger pairs after replay.
- Verification: probe F showed a provider `FAILED` callback left the refund
  `AUTHORIZED`, wrote no ledger rows, and created no obligation.

### W2.4 Post-settlement recovery obligations

- Recovery obligations are created only for the unfunded post-settlement portion.
- `record_recovery_receipt` is service-role only, rejects over-recovery with
  `RECOVERY_EXCEEDS_OBLIGATION`, and moves status to `PARTIALLY_RECOVERED`/`RECOVERED`.
- Verification: probe F rejected an authenticated caller, recorded an evidenced 50.00
  receipt with a balanced `TXN-RCV-*` pair, and rejected 1000.00 against a 200.00
  obligation.

### W2.5 Separate chargeback lifecycle

- `chargeback_cases` statuses `RECEIVED → UNDER_REVIEW → ACCEPTED/REJECTED → CLOSED`.
- `ingest_chargeback` is service-role only; `decide_chargeback` is authenticated with
  ADMIN/SUPER_ADMIN enforcement.
- Open chargebacks hold value; accepted chargebacks write exactly one balanced
  `TXN-CB-*` pair and are counted by ledger reference, not raw status, so a
  rejected-then-closed case cannot be double-counted.
- Verification: probe C rejected unauthorized ingest/decide, accepted one chargeback
  with one balanced pair and no duplicate on replay, and released the hold on rejection.

### W2.6 Explicit dispute split allocations and reconciliation

- `resolve_dispute_financial_outcome` requires explicit non-negative
  `p_refund_amount`/`p_settlement_amount` for `SPLIT_SETTLEMENT`, rejects missing
  allocations with `EXPLICIT_ALLOCATION_REQUIRED`, rejects totals that do not reconcile
  with `ALLOCATION_MISMATCH`, and rejects a refund differing from the recorded
  allocation with `DISPUTE_ALLOCATION_MISMATCH`.
- Funds are not moved; the escrow stays in `DISPUTE_HOLD` and instructions remain
  provider-only.
- Verification: probe D denied DISPATCHER, rejected non-reconciling and missing
  allocations, accepted a 600/400 split, and rejected a mismatching refund request.

---

## 6. Live database verification

All probes ran against the dev database. Accounting probes ran inside transactions and
ended with `ROLLBACK`; no probe data remains (live counts below).

| Probe | Result |
|-------|--------|
| A1 balance trigger | Unbalanced reference rejected: `LEDGER_TRANSACTION_UNBALANCED: ... debit 10.00 <> credit 9.00` |
| A2 immutability | Financial update rejected: `LEDGER_APPEND_ONLY`; `reconciliation_status` update allowed |
| A3 canonical pairs | Balanced pairs accepted |
| B refund accounting | Partial + full refund split correct; commission capped at recognized margin; recovery outstanding 380; idempotent replay wrote no duplicates; all references net 0.00; intent became `REFUNDED` |
| C chargebacks | Unauthorized ingest/decide rejected; accepted case one balanced pair, replay idempotent; rejected case released hold; position open 0 / accepted 200 / held 800 |
| D disputes | DISPATCHER denied; missing/non-reconciling/mismatching allocations rejected; 600/400 split recorded; escrow stayed `DISPUTE_HOLD`; no funds moved |
| E reservation interaction | Refund reservation of 300.00 capped settlement release at 700.00; settlement + refund never consumed the same value; state `RELEASED`; settlement `EXECUTED` |
| F recovery and failure | Authenticated recovery rejected; evidenced receipt recognized with balanced pair; over-recovery rejected; provider failure recognized no accounting and no obligation |

Post-verification live state:

- `financial_ledger_entries`: 6 rows (historical), all transaction references net `0.00`; 2 legacy rows remain `PENDING` (pre-existing), no new probe rows.
- `refund_instructions`, `recovery_obligations`, `recovery_receipts`, `chargeback_cases`: 0 rows.
- New tables have RLS enabled with SELECT-only grants for `authenticated` and
  `service_role`; no `anon` access.
- `escrow_financial_position` is `service_role`-only.
- `resolve_dispute_financial_outcome` exists only as the 6-argument signature; the old
  4-argument version was dropped.

Protected hashes (live `md5(pg_get_functiondef)`):

| Function | Hash |
|----------|------|
| `approve_settlement` | `762a6360e91aed28e439b78664ae74ea` |
| `confirm_payment_via_webhook` | `a0c707f6a7dadb96bf675837bf5025fe` |
| `initiate_payment_intent` | `a46b817f5b77e6afa99e64ad31a086f5` |
| `accept_and_finalize_contract` | `c32f0e9dda8457837c9a515a024eaffe` |
| `complete_contract` | `587acdd250a4b7cc347fedd91321f736` |
| `get_escrow_with_details` | `a3612afc7e9858f365a7db3ac51b9c6c` |
| `update_platform_fee_config` | `b07ddb8422d658227283c8421f86ad1a` |
| `raise_dispute_hold` | `30ada0881601c8b9cad81be14966386d` |

---

## 7. Automated verification

Commands run from `web/`:

| Command | Result |
|---------|--------|
| `npx vitest run src/modules/mod-013-financial-infrastructure/__tests__/ws2-accounting-reconciliation.test.ts src/modules/mod-013-financial-infrastructure/__tests__/ledger-and-reconciliation.test.ts` | **2 files, 22 tests passed** |
| `npm run test` | **146 files, 3106 tests passed** |
| `npx tsc --noEmit` | **exit 0**, no diagnostics |
| `npx eslint <7 changed files>` | **exit 0**, no findings |
| `npm run build` | **exit 0**, production build completed, all routes compiled |

The WS2 test file adds 10 tests covering:

1. historical funding from `REFUNDED` intents and the conservation identity;
2. aligned reconciliation with funded refunds;
3. detection of a confirmed refund without its ledger pair;
4. recovery receipt reconciliation and outstanding value;
5. open chargeback as `PENDING` and accepted chargeback as recognized;
6. conservation mismatch reporting;
7. refund/recovery/commission transfer-mirror pair construction;
8. recovery receipt and chargeback pair construction;
9. explicit overfunding fields with the funding cap preserved;
10. overfunding reported as a reconciliation discrepancy (`FUNDING_OVERFUNDED`).

The full suite also re-ran the updated release-finality assertion; its intent
(decision-only dispute semantics, `fundsMoved: false`, escrow remains in
`DISPUTE_HOLD`) is preserved while the instruction flags are now allocation-driven.

---

## 8. Security and authority verification

- Participant access is limited to the escrow's own shipper/transporter; governance
  `ADMIN`/`SUPER_ADMIN` retains read access.
- `MODERATOR` has no financial authority: dispute resolution remains enforced in the
  database and probe D confirmed DISPATCHER/MODERATOR-style callers are denied.
- `service_role` is narrowly privileged: refund confirmation, settlement confirmation,
  chargeback ingestion, recovery receipts and the position function are service-role
  only; it is not used for caller-scoped financial decisions.
- Functions use pinned `search_path`; no client-trusted amount, status or authority is
  accepted as final.
- No new client write grants were added; the new tables are SELECT-only for clients.
- Reconciliation route reads through the caller-scoped Supabase client and preserves
  participant scoping.

---

## 9. Idempotency, immutability and reconciliation

- Ledger immutability is enforced by trigger; only `reconciliation_status` may be
  updated after insert.
- Refund, settlement, chargeback and recovery writes are idempotent: replaying the same
  provider event or receipt reference does not add ledger rows or duplicate obligations
  (probes B, C, F).
- Every new transaction reference is one balanced DEBIT/CREDIT pair; historical
  references remain net `0.00`.
- The reconciliation endpoint now reports refund, recovery, chargeback and conservation
  mismatches, and no longer ignores WS2 records.
- A legacy settlement reference (`settle-f53a085e-...`) remains `PENDING` with no
  external evidence; this is pre-existing dev data, not a WS2 regression.

---

## 10. Blocked and not-verified items

- **BLOCKED EXTERNAL — real provider execution.** Refund, settlement and chargeback
  execution against M-Pesa/e-Mola/mKesh/bank/card providers was not performed. M-Pesa
  portal access is unavailable; e-Mola/mKesh contracts are unverified; card/bank and
  chargeback contracts are unknown. Verification used provider-shaped payloads and
  rolled-back database probes only.
- **BLOCKED EXTERNAL — provider-side processing fees.** How providers deduct processing
  fees at refund/settlement/chargeback time is unknown, so no fee policy was invented.
- **Not run — clean-room migration replay.** A destructive reset/replay was not
  authorized. Migrations were applied forward-only to dev and the applied set was not
  rewritten.
- **Not activated — recovery scheduler.** Scheduling recurring recovery collection is a
  deployment/ops decision outside this workstream.
- **No operator UI.** Recovery receipts and chargeback ingestion are exposed as
  service-role RPCs only; there is no new admin screen in this stage.
- Verification was performed against seeded/legacy dev data, which is not acceptance
  evidence for provider behaviour.

---

## 11. Acceptance statement and repository state

**W2 acceptance criteria, as approved in Stage A, are met for the in-scope accounting
model**: escrow-level availability, canonical and append-only ledger controls with the
conservation invariant, refund recognition with proportional commission reversal,
post-settlement recovery obligations, a separate chargeback lifecycle, and explicit
dispute split allocations with reconciliation. The corresponding live probes,
invariant/security/idempotency checks, unit tests, type check, lint and production build
all passed.

This statement is limited to the accounting model. Provider-side execution, provider
processing fees and chargeback contract behaviour remain externally blocked. **Overall
I-7 is not declared complete by this report.**

Final repository state:

- HEAD `37a755f313648ed28bd72b75e9de85b594c10dd6`; `origin/main...HEAD = 0 1`.
- No commits, no push, no deploy.
- Untracked Stage B artifacts: migrations `096–101`, the WS2 test and this report.
  Modified in place: `reconciliation-service.ts`, `ledger-entry-service.ts`, the
  reconciliation and dispute routes, the refund webhook route, and the release-finality
  test.
- Pre-existing uncommitted work and untracked reports were preserved.
- Dev database still contains only the original 6 ledger rows; all probe transactions
  were rolled back.

---

## Final Acceptance Verification Addendum (2026-12-08)

Focused verification of the three outstanding points, using the Stage B report, the
migration source, the application code and the development database. Read-only
inspection came first; corrections were made only where a live rolled-back probe
demonstrated a real defect.

### A. Full-refund escrow closure — **PASS (defect found and corrected)**

**Finding.** `public.confirm_refund_via_webhook()` closed an escrow after a full refund
while an open chargeback hold remained. Probe G1 (rolled back), escrow 1000.00 with a
200.00 `RECEIVED` chargeback and an 800.00 full refund, produced:

```
state=ESCROW_CLOSED, chargeback_open=200.00, reserved_settlements=0.00
```

The closure predicate checked `refundable_balance`, `held_balance`, executed/reserved
settlements and the escrow state, but never `chargeback_open`. Because the open hold
already reduced both balances to zero, the hold was concealed by closure.

**Correction.** Forward-only migration
`102_i7_ws2_refund_closure_guard.sql` replaces only
`public.confirm_refund_via_webhook()`, adding an explicit
`v_chargeback_open_after = 0` closure condition. Accepted chargebacks are confirmed
outflows and do not block closure by themselves; only `RECEIVED`/`UNDER_REVIEW` holds do.
Settlement reservations and `DISPUTE_HOLD` were already guarded and were left unchanged.
No protected function, historical row or client grant was touched.

**Post-fix evidence (probe G, rolled back):**

| Scenario | Result |
|----------|--------|
| G1 full refund + 200.00 open chargeback | `state=FUNDS_LOCKED`, `chargeback_open=200.00` |
| G2 full refund + 300.00 APPROVED settlement reservation | `state=FUNDS_LOCKED`, `reserved_settlements=300.00` |
| G3 full refund while `DISPUTE_HOLD` | `state=DISPUTE_HOLD` |

Relevant callers were inspected: full-refund closure is written directly by
`confirm_refund_via_webhook()`. The internal `advance_escrow_state()` primitive is not
invoked by this path (settlement release moves to `RELEASE_ELIGIBLE`, not
`ESCROW_CLOSED`) and retains its existing FIN-01 settlement/ledger guards.

### B. Confirmed funding and overfunding — **PASS (gap found and corrected)**

**Finding.** `public.escrow_financial_position()` computed
`confirmed_funding := LEAST(escrow.amount, SUM(CONFIRMED/REFUNDED intents))`. When
confirmed intents exceeded the escrow amount, the excess was silently discarded and the
capped value could reconcile as fully aligned.

**Correction.** Forward-only migration
`103_i7_ws2_overfunding_detection.sql` replaces only
`public.escrow_financial_position()`. Existing funding semantics are preserved:
`confirmed_funding` remains capped, `REFUNDED` intents still count as historical
funding, and refund/availability formulas are unchanged. The function now additionally
returns `intent_total`, `overfunding_amount` and `funding_exceeds_escrow`.

Application code mirrors and reports the discrepancy:

- `reconciliation-service.ts`: `EscrowFinancialPosition` gains the three fields;
  `buildEscrowPosition()` computes them.
- A new mismatch type `FUNDING_OVERFUNDED` is emitted with expected `escrow_amount` and
  actual `intent_total`, so the escrow reports `MISMATCH_DETECTED` rather than silently
  aligning.

**Post-fix evidence (probe H, rolled back):**

```
H1_OVERFUNDED: escrow=1000.00, intents=1200.00, funding=1000.00,
               overfunding=200.00, exceeds=true
H2_EXACT:      escrow=1000.00, intents=1000.00, funding=1000.00,
               overfunding=0.00, exceeds=false
```

### C. Migration reproducibility — **PASS (readiness); clean replay NOT EXECUTED**

Inspected `096–103` for ordering, dependencies, source/live consistency and replay
viability.

- Ordering is dependency-correct: `096` foundation → `097` positions/refund/settlement
  RPCs → `098` refund recognition → `099` chargeback/dispute → `100` protected-hash
  assertions → `101` historical funding repair → `102` closure guard → `103`
  overfunding reporting.
- `096` is deliberately first-application only: it checks prerequisites, rejects an
  existing `recovery_obligations`/`chargeback_cases`, verifies historical ledger balance
  before adding the deferred trigger, then creates tables/columns/triggers. Re-running it
  on an already-migrated schema is expected to fail; that is not a clean-replay defect.
- Source/live consistency was exercised by re-applying `097–103` in order on the
  migrated dev schema inside a single transaction and rolling back. All files applied
  cleanly and `100` re-verified the protected hashes. Result: `REPLAY OK`.
- No replay defect was identified in `096–103`. A true clean-database replay was **not
  executed** because it requires a destructive reset/isolated database, which is outside
  this authorization. `096`'s readiness was verified from its preconditions/DDL and the
  fact that it applied successfully as the first WS2 migration; the remaining chain was
  verified by the rolled-back re-application above.
- Limitation: `100`'s `md5(pg_get_functiondef())` assertions are PostgreSQL
  version/formatting sensitive; they are valid for the dev PG18 target but a clean replay
  on a different major version should re-baseline them intentionally.

### Verification summary

| Check | Result |
|-------|--------|
| A — full-refund closure vs settlement/chargeback/dispute | **PASS** after migration 102 |
| B — overfunding explicit, funding semantics preserved | **PASS** after migration 103 |
| C — ordering/dependencies/source-live readiness | **PASS**; clean replay **NOT EXECUTED** |
| Focused Vitest (WS2 + ledger/reconciliation) | **2 files, 22 tests passed** |
| Full Vitest | **146 files, 3106 tests passed** |
| `npx tsc --noEmit` | **exit 0** |
| Changed-file `npx eslint` | **exit 0** |
| `npm run build` | **exit 0** |
| Protected I-6/I-7 hashes | **unchanged** (all eight re-verified live) |
| Live data after probes | 6 ledger rows; 0 refunds/obligations/receipts/chargebacks |

### Remaining limitations

- Real provider refund/settlement/chargeback execution and provider-side processing
  fees remain **BLOCKED EXTERNAL** (unchanged from Stage B).
- Clean-database replay was not executed; only replay readiness and a rolled-back
  re-application of `097–103` were verified.
- `advance_escrow_state()` remains an internal governance primitive with its existing
  settlement/ledger guards; it is not part of the full-refund closure path and was not
  expanded to chargeback policy.
- The dev dataset is legacy/seeded and is not acceptance evidence for provider behaviour.

### Recommendation

**ACCEPT Workstream 2.** The three outstanding points are resolved: full-refund closure
now respects open chargeback holds (alongside settlement reservations and dispute holds),
overfunding is explicitly reported without changing funding/refund semantics, and the
migration chain is dependency-correct with source/live replay readiness verified. The
remaining items are external-provider or clean-environment verification constraints, not
accounting-model defects. Overall I-7 is **not** declared complete by this addendum.

# I-7.4.1 — Refund Authority & State-Boundary Correction

**Status:** COMPLETE (implementation + development verification)
**Scope:** I-7.4.1 only. External refund submission/confirmation is deferred to I-7.4.2.
**Baseline commit:** `37a755f313648ed28bd72b75e9de85b594c10dd6` (`main`)
**Development project:** `cvdggspiudmudbbdkjrc`
**Commit/push:** none. All work remains uncommitted in the working tree.

---

## 1. What changed

### 1.1 Dedicated refund model — migration 089

New table `financial_schema.refund_instructions` (`089_i741_refund_authority.sql`),
with real foreign keys:

| Column group | Detail |
|---|---|
| Identity | `id`, unique `refund_reference` |
| Origin | `escrow_id → financial_schema.escrow_records`, `payment_intent_id → financial_schema.payment_intents`, optional `dispute_id → logistics_schema.dispute_cases` |
| Amount | `refund_type ∈ (FULL, PARTIAL)`, `amount > 0`, ISO-3 `currency`, `recipient_id → auth.users` |
| Lifecycle | `REQUESTED / AUTHORIZED / REJECTED / AWAITING_EXTERNAL_CONFIRMATION / CONFIRMED / FAILED` |
| Authority | `authorized_by/at`, `rejected_by/at/reason` |
| External (server-only, unreachable in 7.4.1) | `external_execution_reference`, `external_confirmation_status`, `confirmed_at` |
| Integrity | `UNIQUE (created_by, idempotency_key)`, status→authority/rejection/confirmation check constraints, `version`, `is_deleted` |
| Audit | `trg_refund_instructions_financial_audit` → `financial_schema.audit_financial_change()` |

Indexes: `escrow_id`, `payment_intent_id`, `status`.

RLS: enabled. Single `refund_instructions_read` policy allows ADMIN/SUPER_ADMIN,
the creator, or a booking participant. Table grants are `SELECT` only for
`authenticated`/`service_role`; `INSERT/UPDATE/DELETE` are revoked from PUBLIC,
anon and authenticated. All writes therefore go through SECURITY DEFINER RPCs.

### 1.2 Refund RPCs (089)

All are `SECURITY DEFINER`, `search_path = pg_catalog, public`, execute granted to
`authenticated` only (revoked from PUBLIC/anon/service_role).

- `create_refund_request(...)` — participants or governance may record a request.
  Rejects non-participants, unconfirmed original payments, currency mismatch,
  wrong recipient (must be the booking shipper), disputes without a recorded
  refund-supporting decision, amounts above the remaining refundable balance,
  non-positive amounts, and idempotency-key reuse with different parameters.
  Locks the payment intent row and sums only
  `AUTHORIZED/AWAITING_EXTERNAL_CONFIRMATION/CONFIRMED` rows.
- `authorize_refund_request(...)` — ADMIN/SUPER_ADMIN only. Re-validates payment
  confirmation, escrow/currency linkage, recipient, and the remaining balance
  under row lock. Idempotent on already-AUTHORIZED. **Writes no ledger entry and
  no escrow state.**
- `reject_refund_request(...)` — ADMIN/SUPER_ADMIN only, requires a 1..500
  character reason, rejects non-REQUESTED states, idempotent on already-REJECTED.
  Moves no funds.

A dispute decision can establish the obligation (and its reference is preserved)
but cannot authorize or execute a refund; authorization remains a separate
ADMIN/SUPER_ADMIN act.

### 1.3 REFUND removed from the settlement path (089)

The 088 bodies of the following functions were re-created with explicit REFUND
rejection; all other behaviour (I-6 completion gate, FULL/MILESTONE/split
semantics, idempotent instruction/confirmation, ledger finality) is unchanged:

- `create_settlement_request` → `REFUND_REQUIRES_DEDICATED_WORKFLOW`
- `execute_settlement` → `REFUND_NOT_SETTLEMENT` (checked before any idempotent
  completion or escrow/ledger work)
- `confirm_settlement_via_webhook` → `REFUND_NOT_SETTLEMENT` (checked before any
  provider-confirmation work)

A historical REFUND settlement row can therefore never reach
`RELEASED`/`PARTIAL_RELEASE` through the settlement workflow.

### 1.4 `refund_coordinations` RLS — migrations 089 + 090

089 removed the legacy `Moderator admin full refund coordination access` policy.
090 (`090_i741_refund_coordinations_rls.sql`) replaces the intermediate single
policy with one policy per command:

| Command | Policy | Rule |
|---|---|---|
| SELECT | `refund_coordinations_select` | ADMIN/SUPER_ADMIN, creator, or recipient |
| INSERT | `refund_coordinations_insert` | ADMIN/SUPER_ADMIN |
| UPDATE | `refund_coordinations_update` | ADMIN/SUPER_ADMIN |
| DELETE | `refund_coordinations_delete` | ADMIN/SUPER_ADMIN |

Direct write privileges remain revoked, so the table stays read-only today;
the per-command policies are defence in depth. MODERATOR appears in no policy.
No existing rows were deleted (0 rows existed before and after).

### 1.5 Application layer

| File | Change |
|---|---|
| `integration-wiring.ts` | New RBAC resources/actions: `refund_request` (SHIPPER/TRANSPORTER/ADMIN/SUPER_ADMIN), `refund_read` (SHIPPER/TRANSPORTER/ADMIN/SUPER_ADMIN), `refund_authorize` and `refund_reject` (ADMIN/SUPER_ADMIN). MODERATOR is absent from all four. |
| `app/api/settlements/route.ts` | Settlement allow-list is `FULL/MILESTONE`; explicit `REFUND` rejection instead of defaulting to `FULL`. |
| `settlement-execution-service.ts` | `REFUND` removed from the valid type list and from `createRequest`; `execute` returns `refund_not_settlement` before any RPC. |
| `infrastructure/services/refund-authorization-service.ts` | New caller-scoped service for create/authorize/reject. No provider adapter, no admin client, no fund movement; results always report `fundsMoved: false`. |
| `app/api/refunds/route.ts` | POST request (RBAC `refund_request`) with forbidden client authority/execution fields, input validation and idempotency key; GET read (`refund_read`). |
| `app/api/refunds/[id]/authorize/route.ts` | POST, RBAC `refund_authorize`. |
| `app/api/refunds/[id]/reject/route.ts` | POST, RBAC `refund_reject`, reason required. |

Client-supplied authority/execution fields (`status`, `authorized_by`,
`external_confirmation_status`, `confirmed_at`, `currency`, etc.) are rejected
before the RPC is called.

---

## 2. Live migration state

| Version | Name |
|---|---|
| `20261202132856` | `090_i741_refund_coordinations_rls` |
| `20261202131414` | `089_i741_refund_authority` |
| `20261202121521` | `088_i7_fin01_release_finality` |

File hashes (SHA-256):

- `089_i741_refund_authority.sql` — `84EC3C8E46A6AEA5809CD4D912D12A574D9380BA12586909DF6B8B6C6E28AA0C`
- `090_i741_refund_coordinations_rls.sql` — `AC9BCB38B830FF2E68D3003E435A830CC4B3E10FAA3A4343EAB74A66C36692FE`

Refund RPC definition hashes:

| Function | Definition hash | ACL |
|---|---|---|
| `create_refund_request` | `f08af634ec5fbeae24a0497fd3eab404` | `{postgres=X, authenticated=X}` |
| `authorize_refund_request` | `fe7a388258a37fcf470917989ba28d7c` | `{postgres=X, authenticated=X}` |
| `reject_refund_request` | `bab4b4863da0197b177f93d7adf5f8ce` | `{postgres=X, authenticated=X}` |

Protected I-6/I-7 function definitions and ACLs are byte-identical to 088
(`approve_settlement`, `confirm_payment_via_webhook`, `initiate_payment_intent`,
`accept_and_finalize_contract`, `complete_contract`, `get_escrow_with_details`,
`update_platform_fee_config`, `raise_dispute_hold`).

Data state after verification (unchanged baseline):

```
refunds=0  settlements=2  refund_settlements=0
refund_coordinations=0  ledger=6  escrows=1
```

---

## 3. Verification evidence

| Check | Result |
|---|---|
| Focused test `src/__tests__/i7-4-1-refund-authority.test.ts` | **25/25 passed** |
| Full Vitest | **143 files / 3043 tests passed** |
| `npx tsc --noEmit` | **clean** |
| `npm run build` | **success**; `/api/refunds`, `/api/refunds/[id]/authorize`, `/api/refunds/[id]/reject` emitted |
| ESLint on new/changed I-7.4.1 files | **0 errors** (1 pre-existing unused-var warning in `settlement-execution-service.ts`); repository-wide lint still reports the pre-existing 252-error baseline, unrelated to this change |

### 3.1 Rolled-back live functional probes (18/18 PASS)

Executed inside `BEGIN … ROLLBACK` against the development project; no rows
persisted.

1. Participant creates PARTIAL request → `REQUESTED`
2. Same idempotency key replays → `refund_request_exists`
3. Same key with different amount → `IDEMPOTENCY_KEY_REUSED`
4. Amount 600000 vs balance 500000 → `REFUND_EXCEEDS_REFUNDABLE_BALANCE`
5. Zero amount → `INVALID_REFUND_AMOUNT`
6. Pending (unconfirmed) original payment → `ORIGINAL_PAYMENT_NOT_CONFIRMED`
7. Non-participant without governance → `ACCESS_DENIED`
8. MODERATOR authorizes → `ACCESS_DENIED: only ADMIN or SUPER_ADMIN may authorize a refund`
9. MODERATOR rejects → `ACCESS_DENIED: only ADMIN or SUPER_ADMIN may reject a refund`
10. SUPER_ADMIN authorizes → `AUTHORIZED`, `funds_moved=false`
11. Re-authorize → `refund_already_authorized`
12. Reject an AUTHORIZED refund → `INVALID_REFUND_STATUS`
13. Second request bounded by remaining balance → `REQUESTED`
14. Blank rejection reason → `INVALID_REJECTION_REASON`
15. SUPER_ADMIN rejects with reason → `REJECTED`
16. `create_settlement_request(REFUND)` → `REFUND_REQUIRES_DEDICATED_WORKFLOW`
17. `execute_settlement(REFUND row)` → `REFUND_NOT_SETTLEMENT`
18. `confirm_settlement_via_webhook(REFUND row)` → `REFUND_NOT_SETTLEMENT`

### 3.2 Rolled-back live RLS probes

| Probe | Result |
|---|---|
| Participant (`SUPER_ADMIN`/shipper) SELECT on `refund_instructions` | sees 1/1 |
| MODERATOR SELECT on `refund_instructions` | sees 0/1 |
| `authenticated` direct `UPDATE refund_instructions` | `42501 permission denied` |
| `authenticated` direct `UPDATE refund_coordinations` | `42501 permission denied` |
| `refund_coordinations` policy set | one policy each for SELECT/INSERT/UPDATE/DELETE; no MODERATOR |
| `app.platform_roles` after probes | unchanged (`SUPER_ADMIN`, `DISPATCHER`) |

---

## 4. Explicitly out of scope / deferred

- **I-7.4.2:** provider submission, external refund execution, authoritative
  refund confirmation, and refund ledger movement. The confirmation columns
  exist but no ordinary RPC can set `CONFIRMED`.
- Reconciliation external statement ingestion.
- `SPLIT_SETTLEMENT`/`REFUND` amount-allocation semantics remain undefined by the
  decision contract; a dispute decision still records the outcome without
  executing a refund.
- No push, deploy, production DB change, provider call, or credential change was
  performed. No reset/restore/stash/clean/amend/history rewrite.
- Pre-existing CRLF-only working-tree modifications and untracked reports were
  preserved untouched.

## 5. Files in this increment

Modified:
- `web/src/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring.ts`
- `web/src/app/api/settlements/route.ts`
- `web/src/infrastructure/services/settlement-execution-service.ts`

Added:
- `web/src/infrastructure/migrations/089_i741_refund_authority.sql`
- `web/src/infrastructure/migrations/090_i741_refund_coordinations_rls.sql`
- `web/src/infrastructure/services/refund-authorization-service.ts`
- `web/src/app/api/refunds/route.ts`
- `web/src/app/api/refunds/[id]/authorize/route.ts`
- `web/src/app/api/refunds/[id]/reject/route.ts`
- `web/src/__tests__/i7-4-1-refund-authority.test.ts`

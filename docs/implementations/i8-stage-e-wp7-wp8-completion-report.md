# I-8 Stage E — WP-7 (Border/Corridor Runtime) and WP-8 (Remaining Shipment Management) Completion Report

**Date:** 2026-12-10
**Status:** WP-7 and WP-8 implemented and verified in the development environment. One least-privilege defect found during recovery verification was fixed forward-only.
**Not claimed:** I-8 completion. WP-9 remains the independent final verification and acceptance gate.
**Development only:** no production, provider, credential or infrastructure change was made. No commit, push, deployment, reset, stash, clean, revert or branch operation was performed.

---

## 1. Recovery outcome and git state

The previous session had already written and applied the Stage E implementation but left no report or verification artifact. This session completed verification, fixed one defect, and produced this report.

| Item | Value |
|---|---|
| Repository | `G:\NexCargo\nexcargov2` |
| Branch | `main` |
| HEAD | `352e709a1c74c147c4ba8e3eb97eff88d70e6568` (unchanged) |
| Working tree at recovery start | 135 entries: 84 modified + 51 untracked, 0 deletions |
| Working tree at final | 138 entries: 84 modified + 54 untracked, 0 deletions |
| Net Stage E inventory effect | +20 entries vs Stage D end: 1 newly modified tracked file, 17 new implementation entries, 2 report artifacts |

The detailed inventory reconciliation, including the Stage D arithmetic discrepancy, is in `i8-stage-e-recovery-audit-addendum.md`. The historical Stage D report was not modified.

---

## 2. Governing requirements and scope

Stage A defines:

- **WP-7 — Border/corridor runtime:** border-crossing events, corridor linkage, compliance records, tracking continuity, and tests. MOD-009 is advisory and does not authorize autonomous customs clearance, legal compliance decisions, external government integration or speculative route optimisation.
- **WP-8 — Remaining shipment management:** recurring contracts and parent/child generation, negotiation lifecycle, amendments, the one-confirmed-booking invariant, and tests. MOD-002 booking/contract state machines remain authoritative.

The implementation reuses WP-3 geofences and the WP-6 shipment/tracking projection. It does not create a second tracking pipeline, a second booking/contract state machine, a generic workflow framework or a background worker.

---

## 3. WP-7 implementation

### 3.1 Migration 111 — `i8_wp7_border_corridor_runtime.sql`

Applied as `i8_wp7_border_corridor_runtime` at `2026-12-09 13:59:16`.

1. **Reference data becomes readable by authenticated sessions**
   - `SELECT` granted on the existing `logistics_schema.regions` and `logistics_schema.logistics_corridors`.
   - Existing migration-014 RLS policies remain the row boundary. No reference rows were inserted or altered.

2. **Advisory corridor linkage**
   - Added `shipments.corridor_assigned_at`, `corridor_assignment_method` and `corridor_assigned_by`.
   - Method is constrained to `ORIGIN_DESTINATION_MATCH`, `HISTORICAL_CORRIDOR` or `USER_CONFIRMED`.
   - `public.assign_shipment_corridor()` requires a shipment party or governance, requires an active corridor, records an audit event on the tracking record, and never changes tracking state.

3. **Border transition attributes and audit**
   - Extended the existing WP-3 `border_crossing_events` table with `from_region_id`, `to_region_id`, `corridor_id`, `validation_status`, `clearance_status`, `event_source`, `delay_minutes`, `notes`, `last_recorded_by` and `last_recorded_at`.
   - Added FK and check constraints for the new attributes.
   - `set_border_event_context()` derives corridor context from the owning shipment and flags the shipment, but never fabricates a crossing. GPS/geofence remains the crossing detector.
   - `border_transition_decisions` is an append-only history table; `log_border_event_decision()` writes one row per changed validation, clearance, delay, region or corridor field.
   - `public.record_border_transition_status()` permits the assigned Driver, the booking Transporter or governance, validates status vocabularies and delay, and appends a tracking event as advisory metadata.

4. **Advisory compliance records**
   - `shipment_compliance_checks` records checkpoint type, status, required documents, findings, notes and checker.
   - Checkpoint types: `CUSTOMS_DOCUMENTATION`, `VEHICLE_LICENSING`, `DRIVER_AUTHORIZATION`, `CARGO_RESTRICTION`, `INSURANCE_VERIFICATION`.
   - Statuses: `PENDING`, `PASSED`, `FAILED`, `FLAGGED`.
   - `public.record_shipment_compliance_check()` is governance-only for non-service callers and appends an advisory tracking event. A `PASSED` row is an observation, never a clearance, approval or shipment blocker.

5. **RLS and privileges**
   - RLS enabled on both new tables.
   - `authenticated` receives `SELECT` only; the tables have no authenticated DML grant.
   - Party/governance policies cover border decisions; party/governance/delegated-reader policies cover compliance checks.
   - The ten Stage E functions are `SECURITY DEFINER`; `anon` was revoked in migration 113 (see §7).

### 3.2 Application layer and APIs

- `RegionalReferenceRepository` — session-scoped reads for regions, corridors, border events, border decisions and compliance checks; all writes go through the database RPCs.
- `RegionalOperationsService` — structural validation and read composition. It rejects unsupported assignment methods, invalid validation/clearance statuses, negative delays and unknown checkpoint types before any call.
- Routes:
  - `GET /api/logistics/regions`
  - `GET /api/logistics/corridors`
  - `POST /api/logistics/[id]/corridor`
  - `GET /api/logistics/[id]/regional`
  - `GET|POST /api/logistics/[id]/compliance`
  - `PATCH /api/logistics/border-events/[eventId]`
- All routes require an authenticated session and RBAC authorization; the database functions re-check ownership and authority.
- Transporter operations detail page renders the shipment regional context and provides minimal corridor-assignment and border-observation forms (`regional-forms.tsx`).

### 3.3 Tracking continuity

- WP-7 never writes `shipment_tracking_records.status`.
- Corridor assignment, border observations and compliance records append to `tracking_events` only.
- The MOD-003 state machine remains the sole lifecycle authority.

---

## 4. WP-7 verification

Executed:

- Static migration-contract tests pin the grants, advisory fields, append-only decision history, GPS-only crossing detection, role checks and compliance vocabulary.
- Mocked service tests prove invalid assignment methods, invalid border statuses and invalid checkpoint types are rejected before any repository call; valid corridor assignment is forwarded; border decisions are grouped under their events; the shipment context exposes the corridor.
- Live catalog verification confirmed:
  - both reference tables grant `SELECT` to `authenticated`;
  - both new tables have RLS enabled with one policy each;
  - both triggers exist on `border_crossing_events` (`BEFORE INSERT` context, `AFTER UPDATE` decision log);
  - all three WP-7 functions are `SECURITY DEFINER`;
  - all ten Stage E functions have `anon_exec = false`, `authenticated_exec = true`, `service_role_exec = true` after migration 113.
- Live data inspection: 7 regions and 3 corridors exist; 0 border events, 0 compliance checks and 0 transition decisions exist. No event was fabricated to create test data.

Not executed in this stage:

- An authenticated HTTP or RPC invocation of the WP-7 write paths against a real session.
- A live border-crossing scenario. The dev database has no crossing rows and this work intentionally does not invent one.

These are WP-9 items, not claims of completion.

---

## 5. WP-8 implementation

### 5.1 Migration 112 — `i8_wp8_shipment_management.sql`

Applied as `i8_wp8_shipment_management` at `2026-12-09 13:59:18`.

1. **Contract amendments**
   - `contract_amendments` stores an immutable delta: amendment reference, contract, proposer, change type, JSON payload, approval status, version link, reviewer and decision notes.
   - At most one `PENDING` amendment exists per contract.
   - `propose_contract_amendment()` requires an active/amended contract and a contract party (or service role). `decide_contract_amendment()` requires the counterparty (or service role), rejects a second decision, advances `contracts.version` only on approval, and appends a `CONTRACT_AMENDED` tracking event.
   - Signed terms are never overwritten; the amendment and its version link are the authoritative record of the change.

2. **Recurring contracts**
   - `recurring_contracts` stores one schedule per parent contract, frequency, interval, start and next-generation time, template and tracking obligation.
   - `recurring_contract_generations` is the idempotency ledger, unique per `(recurring_contract_id, period_key)`.
   - `public.create_recurring_contract()` is Shipper-authorized and requires a complete listing template.
   - `public.generate_recurring_listing()` creates one independent `DRAFT` child listing, writes the ledger row and advances the next period. It never creates a booking or shipment; the normal MOD-001/MOD-002 flow remains the booking authority.
   - A repeated period raises `PERIOD_ALREADY_GENERATED`; the unique index also protects against a race.

3. **Pre-booking negotiation**
   - `negotiation_threads` links one listing Shipper to one eligible Transporter with an expiry and lifecycle status.
   - `negotiation_offers` stores immutable versioned offers and counter-offers.
   - `open_negotiation()` requires a listing party or the named Transporter and verifies Transporter membership.
   - `submit_negotiation_offer()` rejects expired/closed threads, rejects two consecutive offers by the same party (`AWAITING_COUNTERPARTY`) and advances the thread state.
   - `decide_negotiation_offer()` permits only the non-offering party to accept or reject.
   - Acceptance is recorded on the thread; no booking is created automatically.

4. **One-confirmed-booking invariant and reconciliation**
   - WP-6's unique indexes already enforce one shipment per booking, contract and tracking record.
   - Migration 112 reconciles a confirmed booking whose executed contract predates the ContractSigned tracking handoff: it inserts one `CREATED` tracking record if none exists. The WP-6 trigger then materialises the canonical shipment. The operation is idempotent and creates no shipment directly.

### 5.2 Application layer and APIs

- `ShipmentManagementRepository` — session-scoped reads; every write is a database RPC.
- `ShipmentManagementService` — structural validation only; authority remains in the database.
- Routes:
  - `GET|POST /api/contracts/[id]/amendments`
  - `GET|PATCH /api/contracts/amendments/[amendmentId]`
  - `GET|POST /api/contracts/[id]/recurring`
  - `GET|POST /api/recurring/[id]/generate`
  - `GET|POST /api/negotiations`
  - `POST /api/negotiations/[id]/offers`
  - `POST /api/negotiations/[id]/decide`
- RBAC keys added: `contract_amend`, `contract_recurring`, `negotiation`.
- Transporter booking detail page shows amendment history and recurring schedules.

---

## 6. WP-8 verification

Executed:

- Static migration-contract tests pin amendment versioning without rewriting signed terms, the recurring idempotency ledger, the absence of automatic bookings, and the executed-contract reconciliation predicate.
- Mocked service tests prove invalid amendment types, invalid recurring frequency/template, non-positive offer price and invalid offer decisions are rejected before any repository call; valid amendment decisions are forwarded.
- Live catalog verification confirmed:
  - all five WP-8 tables exist with RLS enabled and one policy each;
  - `authenticated` has `SELECT` only on all five; no `anon` table grant;
  - all seven WP-8 functions are `SECURITY DEFINER` and contain their own authorization checks;
  - migration history records 112 as applied.
- Live reconciliation evidence:
  - booking `eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee` (CONFIRMED, contract `3b8ff821-...` ACTIVE/EXECUTED) received tracking `7bd88d8e-3756-45be-96d7-97e58d8d546e` at `2026-12-09 13:59:18.582`.
  - The WP-6 trigger created shipment `e97dded7-f346-4fe1-885f-2277501f35ab` with status `CREATED`.
  - The pre-existing shipment `493e6b1c-d76b-4cc5-8051-810d8ed43185` remains `DELIVERED` for booking `827194cf-...`.
  - Final live counts: 2 shipments, 2 tracking records, 0 amendments, 0 recurring schedules, 0 generations, 0 negotiation threads, 0 offers.

Not executed in this stage:

- An authenticated live execution of the amendment, recurring or negotiation lifecycles. The dev database had no suitable non-destructive session seed; the functions were verified by migration contract, service tests, catalog inspection and live reconciliation rather than by mutating live business rows.
- A repeated-generation idempotency test against the live database.

These are WP-9 items.

---

## 7. Least-privilege defect found and fixed

**Finding:** all ten WP-7/WP-8 functions were created in the `public` schema, whose Supabase default ACL grants `EXECUTE` to `anon`. The `revoke ... from public` in migrations 111/112 did not remove that explicit inherited `anon` grant. The functions all reject a null `auth.uid()`, so this was not an authorization bypass, but it violated least privilege and diverged from the project convention already recorded by migration 033.

**Fix:** migration 113, `i8_stage_e_function_privilege_containment.sql`, applied as `i8_stage_e_function_privilege_containment` at `2026-12-10 08:25:01`. It revokes `EXECUTE` from `anon` for exactly the ten functions and changes nothing else. Post-fix catalog verification: 0 of 10 executable by `anon`; 10 of 10 executable by `authenticated` and `service_role`.

A regression assertion was added to `i8-wp7-wp8-stage-e.test.ts`.

---

## 8. Consolidated verification results

All commands run from `web/`.

| Command | Result | Exit |
|---|---|---|
| `npx vitest run src/__tests__/i8-wp7-wp8-stage-e.test.ts` | 1 file, 21 tests passed | 0 |
| `npx vitest run` | 155 files, 3208 tests passed | 0 |
| `npx tsc --noEmit` | no errors | 0 |
| `npm run build` | production build completed, including all new routes | 0 |
| `npx eslint <Stage E TypeScript files>` | 0 errors; 3 pre-existing unused-import warnings in `integration-wiring.ts` (imports untouched by the Stage E hunks) | 0 |

Database verification was read-only except for applying migration 113:

- target project confirmed as `cvdggspiudmudbbdkjrc`;
- migrations 105–113 present in history;
- Stage D objects intact;
- 7 Stage E tables with RLS enabled and one policy each;
- `authenticated` has `SELECT` only on Stage E tables;
- 10 Stage E functions `SECURITY DEFINER`, `anon` revoked, `authenticated`/`service_role` granted;
- reconciliation row and shipment linkage present.

Supabase security advisors returned only the expected "authenticated can execute SECURITY DEFINER function" notices (intentional RPC surface) plus unrelated pre-existing warnings; no Stage E function remains anonymously executable.

**Evidence classes:** static migration contracts, mocked service tests, live catalog/schema/RLS/grant inspection, live reconciliation data inspection, real production build and full suite. **Not performed:** authenticated end-to-end HTTP/RPC execution of the Stage E write paths, and independent WP-9 acceptance.

---

## 9. Final Git and database state

### Git

- HEAD: `352e709a1c74c147c4ba8e3eb97eff88d70e6568` (unchanged)
- Branch: `main`
- Working tree: **138 entries — 84 modified + 54 untracked, 0 deletions**
- No staging, commit, push, deployment, reset, stash, clean, revert or branch operation.

### Database (development `cvdggspiudmudbbdkjrc`)

- Migrations 108, 109, 110, 111 and 112 remain applied.
- Migration 113 (containment) applied in this session.
- Stage E tables: `border_transition_decisions`, `shipment_compliance_checks`, `contract_amendments`, `recurring_contracts`, `recurring_contract_generations`, `negotiation_threads`, `negotiation_offers`.
- Stage E functions: `assign_shipment_corridor`, `record_border_transition_status`, `record_shipment_compliance_check`, `propose_contract_amendment`, `decide_contract_amendment`, `create_recurring_contract`, `generate_recurring_listing`, `open_negotiation`, `submit_negotiation_offer`, `decide_negotiation_offer`.
- Data: 2 shipments, 2 tracking records; all other Stage E tables 0 rows.

---

## 10. Remaining WP-9 qualifications

Carried forward from Stage D, unchanged unless noted:

1. Authenticated offline-sync end-to-end test with a seeded Driver, fleet, booking and active assignment — outstanding.
2. Real mobile-client outbox persistence/recovery and encrypted storage assessment — no native mobile client exists in the repository; `OfflineOutbox` is a framework-agnostic library.
3. Confirmed booking without a tracking record — **partially addressed by WP-8**: migration 112 created the missing tracking record and shipment for seeded booking `eeeeeeee-....` WP-9 should decide whether that seed row is representative and whether any other historical booking remains unprojected.
4. Dedicated delegated operational-reader RLS isolation test — outstanding, including the new WP-7 compliance policy.
5. WP-1 complete end-to-end upload/storage — outstanding; transactional document persistence only was verified in Stage D.
6. WP-2 real GPS ingestion into generated geometry — outstanding; no existing GPS rows were available for backfill.
7. WP-5 malware scanning — not operational without a configured provider; an unavailable scanner must never return CLEAN.

New Stage E qualifications for WP-9:

8. Execute an authenticated WP-7 corridor-assignment and border-observation flow against a seeded, geofence-detected crossing; do not fabricate a crossing.
9. Execute an authenticated WP-8 amendment proposal/approval, recurring generation (including a repeated-period rejection) and negotiation counter-offer/acceptance against seeded data.
10. Confirm the sealed/immutable nature of `border_transition_decisions`, `contract_amendments` and `negotiation_offers` under concurrent access, and confirm the one-shipment-per-booking invariant under a race.
11. Independent review of the migration-113 privilege fix in the WP-9 acceptance run.

WP-9 must independently verify WP-1 through WP-8 before I-8 can be declared complete.

---

## 11. Change set

### New

- `web/src/infrastructure/migrations/111_i8_wp7_border_corridor_runtime.sql`
- `web/src/infrastructure/migrations/112_i8_wp8_shipment_management.sql`
- `web/src/infrastructure/migrations/113_i8_stage_e_function_privilege_containment.sql`
- `web/src/modules/mod-009-regional/application/services/regional-operations-service.ts`
- `web/src/modules/mod-009-regional/infrastructure/repositories/regional-reference-repository.ts`
- `web/src/modules/mod-002-booking/application/services/shipment-management-service.ts`
- `web/src/modules/mod-002-booking/infrastructure/repositories/shipment-management-repository.ts`
- WP-7 routes under `web/src/app/api/logistics/`
- WP-8 routes under `web/src/app/api/contracts/`, `web/src/app/api/negotiations/` and `web/src/app/api/recurring/`
- `web/src/app/[locale]/(transporter)/transporter/operations/regional-forms.tsx`
- `web/src/__tests__/i8-wp7-wp8-stage-e.test.ts`
- this report and the recovery addendum

### Modified during Stage E

- `web/src/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring.ts` (RBAC keys)
- `web/src/modules/mod-003-tracking/infrastructure/repositories/shipment-repository.ts` (corridor exposure)
- `web/src/app/[locale]/(transporter)/transporter/operations/[id]/page.tsx`
- `web/src/app/[locale]/(transporter)/transporter/bookings/[id]/page.tsx`
- `web/locales/en/common.json`
- `web/locales/pt/common.json`

---

## 12. Conclusion

WP-7 and WP-8 are implemented in the development environment with forward-only migrations, database-enforced authorization, RLS-backed reads, advisory-only compliance handling and no duplicate tracking, booking or contract lifecycle. The Stage E test file, full suite, type check, lint and production build pass. The least-privilege defect found during recovery is fixed and pinned by a regression test.

**I-8 is not declared complete.** WP-9 remains the independent final verification and acceptance gate.

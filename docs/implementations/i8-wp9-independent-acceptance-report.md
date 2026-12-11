# NEXCARGO — I-8 WP-9 Independent Acceptance Verification

**Increment:** I-8 — PostGIS, geofencing, GPS/offline tracking, document safety, logistics operations
**Work package:** WP-9 — independent final verification and acceptance gate
**Repository:** `G:\NexCargo\nexcargov2`
**Branch / HEAD:** `main` / `352e709a1c74c147c4ba8e3eb97eff88d70e6568`
**Environment:** Development only (Supabase `cvdggspiudmudbbdkjrc`)
**Date:** 2026-12-10
**Mode:** Verification and reporting only. No implementation, schema, application, configuration or data change was made. No commit, push, deployment, reset, stash, clean, revert, checkout or branch operation was performed.

**Evidence rule.** Repository evidence, live-database evidence, executed tests, authenticated end-to-end evidence, and inferred behaviour are reported separately and are never conflated. Where a capability was not exercised, it is marked **not verified**, not assumed.

---

## 1. Executive verdict

| WP | Scope | Verdict | Basis |
|---|---|---|---|
| WP-1 | Document version schema repair | **ACCEPT** (qualification: upload/storage E2E not run) | Repo + tests + live RLS/catalog |
| WP-2 | PostGIS foundation | **ACCEPT** | Repo + migration + live geometry execution |
| WP-3 | Geofencing | **ACCEPT** (qualification: no live crossing) | Repo + tests + live catalog/DDL |
| WP-4 | Offline tracking/sync | **ACCEPT** (qualifications: no authenticated sync E2E; no native client) | Repo + tests + live uniqueness/constraints |
| WP-5 | Document safety hardening | **ACCEPT WITH EXTERNAL DEPENDENCY** (no approved scanner) | Repo + tests + live fail-closed DB gate |
| WP-6 | Logistics operations/shipments | **ACCEPT** (qualification: no authenticated API E2E) | Repo + tests + live RLS isolation |
| WP-7 | Border/corridor runtime | **ACCEPT** (qualification: no live border scenario) | Repo + tests + live catalog/grants/triggers |
| WP-8 | Remaining shipment management | **ACCEPT** (qualification: lifecycles not exercised live) | Repo + tests + live catalog/reconciliation |
| WP-9 | Independent acceptance | **THIS REPORT** | — |

**Overall:** WP-1 through WP-8 are **implementation-accepted** against repository, migration, test and live-database evidence. **I-8 is not operationally ready** and must not be declared complete on the strength of migrations and unit tests alone: authenticated end-to-end execution of the new write paths, a real malware scanner, real GPS ingestion, and a native mobile outbox remain unverified. Those are recorded as operational-readiness gaps, not as implementation failures.

No acceptance-blocking defect was found. Three LA decisions and a set of qualifications are recorded in §10–§12.

---

## 2. Baseline and Git state

| Check | Result |
|---|---|
| Repository | `G:\NexCargo\nexcargov2` |
| Branch | `main` |
| HEAD | `352e709a1c74c147c4ba8e3eb97eff88d70e6568` |
| Working-tree entries at verification start | **138** (84 modified + 54 untracked), 0 deletions, 0 staged |
| Working-tree entries at verification end | **139** (84 modified + 55 untracked) — adds this report only |
| Checkpoint object | present (unchanged) |

The working tree matches the Stage E final state exactly (138 entries: 84 modified + 54 untracked). All Stage B–E artifacts and all pre-existing uncommitted work are present. This verification added exactly one untracked file: this report.

`113_i8_stage_e_function_privilege_containment.sql` is present and applied. No file was staged, committed or reverted.

---

## 3. WP evidence matrix

| WP | Migrations | Live schema evidence | Test evidence | Authenticated E2E |
|---|---|---|---|---|
| WP-1 | (none new; schema repair in repo) | `documents`, `document_versions`, `document_scan_audit` RLS enabled; document version policies present | Full suite green (see §8); document route/version tests included | **Not run** (upload/storage) |
| WP-2 | 105 | PostGIS 3.3.7; `gps_location_updates.location` generated `ST_SetSRID(ST_MakePoint(longitude,latitude),4326)`; GiST index; live insert returned `POINT(28.0473 -26.2041)` SRID 4326 (rolled back) | `i8-wp2-postgis-foundation.test.ts` | Real GPS ingestion not exercised (0 GPS rows) |
| WP-3 | 106 | `geofences` RLS on; `border_crossing_events` RLS on, SELECT-only for authenticated; unique open-event index `uq_border_crossing_open`; `evaluate_geofences` SECURITY DEFINER, anon denied | `i8-wp3-geofencing.test.ts` | No live crossing (no rows; not fabricated) |
| WP-4 | 108, 110 | `client_event_id` + partial unique index `uq_gps_location_updates_tracking_client_event`; six range CHECKs; `driver_owns_tracking` DEFINER; restrictive ownership policy | `i8-wp4-offline-sync.test.ts` | Not run (no seeded driver/assignment); idempotency proven transactionally |
| WP-5 | 107 | `enforce_document_scan_gate` DEFINER trigger; CLEAN requires `scanned_at`+`scan_engine`; trusted statuses require CLEAN; scan audit trigger | `i8-wp5-document-safety.test.ts` | No scanner configured (by design, fail-closed) |
| WP-6 | 109 | `shipments` RLS on, SELECT-only authenticated; unique `(booking_id)`, `(contract_id)`, `(shipment_tracking_id)`; create/sync triggers present | `i8-wp6-logistics-shipments.test.ts` | Not run (HTTP), DB-role isolation verified |
| WP-7 | 111 | reference SELECT grants; `border_transition_decisions` RLS append-only; compliance tables RLS; triggers `trg_border_event_context`, `trg_border_event_decision`; 3 RPCs DEFINER & anon-contained | `i8-wp7-wp8-stage-e.test.ts` | No live border scenario |
| WP-8 | 112 | `contract_amendments`, `recurring_contracts`, `recurring_contract_generations`, `negotiation_threads`, `negotiation_offers` RLS on, SELECT-only; 7 RPCs DEFINER & anon-contained; reconciliation verified | `i8-wp7-wp8-stage-e.test.ts` | Lifecycles not exercised live |

---

## 4. Migration 113 — anon containment review (mandatory)

**Migration:** `web/src/infrastructure/migrations/113_i8_stage_e_function_privilege_containment.sql`
**Applied:** `i8_stage_e_function_privilege_containment` at `2026-12-10 08:25:01` UTC (dev).

The migration revokes `EXECUTE ... FROM anon` on exactly ten `public` functions:

`assign_shipment_corridor`, `record_border_transition_status`, `record_shipment_compliance_check`, `propose_contract_amendment`, `decide_contract_amendment`, `create_recurring_contract`, `generate_recurring_listing`, `open_negotiation`, `submit_negotiation_offer`, `decide_negotiation_offer`.

**Independent post-fix catalog result:**

| Function | `anon` EXECUTE | `authenticated` EXECUTE | `service_role` EXECUTE | Result |
|---|---|---|---|---|
| all ten Stage E RPCs | **false** | true | true | PASS |

The ten functions now hold `proacl = {postgres=X/postgres, authenticated=X/postgres, service_role=X/postgres}`. Function bodies were not altered. No other object was touched by 113.

**Collateral finding (hygiene, not a bypass).** Five `logistics_schema` **trigger** functions retain the default `PUBLIC`/`anon` EXECUTE inherited from the schema default ACL: `create_shipment_from_tracking`, `sync_shipment_from_tracking`, `audit_document_scan_change`, `set_border_event_context`, `log_border_event_decision` (plus infrastructure helpers such as `_set_updated_at`). All five return `trigger` and are attached to their tables; calling one directly returns `0A000: trigger functions can only be called as triggers` (independently executed). They are therefore **not an anonymous execution surface**. This is a least-privilege hygiene observation only; LA may request a follow-up containment migration, but it does not block acceptance.

**Conclusion:** migration 113 achieved exactly its stated objective — the ten Stage E RPCs are no longer anonymously executable, with authenticated/service_role grants intact and no functional change. **PASS.**

---

## 5. Chronology reconciliation (mandatory)

The Stage E report recorded implementation file timestamps of `2026-12-09 15:57–16:30` against migration-history times of `13:59:16` / `13:59:18`. This appeared to place files *after* the migrations that supposedly applied them.

**Reconciliation:** the workstation timezone is **South Africa Standard Time (UTC+02:00)**; Supabase migration-history timestamps are **UTC**.

| Object | File mtime (local) | File mtime (UTC) | DB applied (UTC) | Consistent? |
|---|---|---|---|---|
| 111 WP-7 | 2026-12-09 15:57:26 | 13:57:26 | 13:59:16 | Yes — file written ~2 min before apply |
| 112 WP-8 | 2026-12-09 15:58:46 | 13:58:46 | 13:59:18 | Yes — file written ~32 s before apply |
| 113 containment | 2026-12-10 10:24:56 | 08:24:56 | 08:25:01 | Yes — file written ~5 s before apply |

Checked with `Get-TimeZone` (UTC+02:00) and `LastWriteTime.ToUniversalTime()`.

**Conclusion:** the apparent discrepancy is a **local-time vs UTC presentation artifact**, not an ordering anomaly. Files were authored before they were applied. The "15:57–16:30" range was local time; the later end reflects application/service files written after the two migrations. There is no evidence of files being changed after application. **RESOLVED.**

---

## 6. RLS, RBAC and immutability findings

### 6.1 Row-level isolation (live, role-simulated within rolled-back transactions)

Executed with `SET LOCAL ROLE authenticated` and a JWT `sub` claim, then `ROLLBACK`. This is **database-role simulation**, not authenticated HTTP E2E.

| Principal | `shipments` visible | Expected | Result |
|---|---|---|---|
| Shipper `666ed3aa…` (party) | 1 (`493e6b1c…`) | own only | PASS |
| Transporter `e0fe13fd…` (party) | 1 (`493e6b1c…`) | own only | PASS |
| Unrelated `99999999…` | 0 | none | PASS |
| Governance SUPER_ADMIN `11111111…` | 2 | all | PASS |
| Dispatcher `33333333…` (no delegation) | 0 | none | PASS |
| Delegated reader (temporary `operational_read` delegation, rolled back) | 1 (`493e6b1c…`) | principal's scope | PASS |

The delegated principal resolved correctly via `transporterscope(auth.uid())`, and the `Shipments delegated operational read` policy admitted exactly the principal's shipment. This closes the Stage D "delegated reader isolation" qualification for the shipments projection.

### 6.2 Anon containment

`has_table_privilege('anon', …)` is **false** for SELECT and INSERT on `shipments`, `shipment_tracking_records`, `border_crossing_events`, `cross_border_compliance_records`, `regions` and `logistics_corridors`. No anon table grant exists on the Stage E tables.

### 6.3 Append-only / immutability

- `tracking_events`: authenticated has **INSERT, SELECT only**; no UPDATE/DELETE grant, no UPDATE/DELETE policy. Append-only enforced by grant + RLS.
- `gps_location_updates`: authenticated **INSERT, SELECT only**; no UPDATE/DELETE. Append-only.
- `border_crossing_events` / `border_transition_decisions`: authenticated **SELECT only**. Decisions appended by DEFINER trigger `trg_border_event_decision` on UPDATE; no direct client DML.
- `documents` / `document_versions`: immutability triggers `trg_documents_immutability`, `trg_document_versions_immutable` present; scan gate trigger present.

### 6.4 Concurrency / uniqueness

- GPS idempotency: inserting the same `(tracking_id, client_event_id)` twice with `ON CONFLICT DO NOTHING` left exactly **1** row (rolled back). The partial unique index is effective.
- Out-of-range latitude `95` was rejected with `23514` against `gps_location_updates_latitude_check` (transaction aborted, no persistence).
- One-shipment-per-booking/contract/tracking is enforced by three partial unique indexes.

Uniqueness was verified by index behavior and a transactional duplicate-insert test. A true multi-session race was not simulated.

### 6.5 Database-level authorization

The ten Stage E RPCs and the WP-6 predicate `driver_owns_tracking`, `delegated_*` resolvers and district helpers are `SECURITY DEFINER` with pinned `search_path`. Authorization is re-checked inside the functions (party/governance/transporter ownership). RLS remains the outer boundary.

---

## 7. Booking / tracking / shipment reconciliation

Live state (dev):

| Entity | Count / value |
|---|---|
| `shipments` | 2 |
| `shipment_tracking_records` | 2 |
| shipment `493e6b1c…` | booking `827194cf…`, tracking `ce28e62d…`, status `DELIVERED` |
| shipment `e97dded7…` | booking `eeeeeeee-…`, tracking `7bd88d8e…`, status `CREATED` |

**Reconciliation origin.** Migration 112 §8 backfills a `CREATED` tracking record for confirmed bookings on `ACTIVE`/`EXECUTED` contracts that have no tracking record, then the WP-6 trigger materialises exactly one shipment. It is set-based and idempotent; it hardcodes no ID. Booking `eeeeeeee-…` is a **pre-existing seeded development fixture** (SUPER_ADMIN shipper `11111111…`, transporter `22222222…`). Its tracking/shipment rows are the intended result of the reconciliation predicate, not fabricated test data created by this verification.

**Assessment.** The one-confirmed-booking-to-one-shipment invariant is upheld and the missing-tracking state is repaired. The seeded booking's presence is a development-data question for LA (§10), not a logic defect.

---

## 8. Executed verification commands and results

All commands run from `web/`.

| Command | Result |
|---|---|
| `npx tsc --noEmit` | see §8.1 |
| `npm run test` (`vitest run`) | see §8.1 |
| `npm run lint` (`eslint`) | see §8.1 |
| `npm run build` (`next build`) | see §8.1 |

### 8.1 Results

| Command | Result | Exit |
|---|---|---|
| `npx tsc --noEmit` | no diagnostics | 0 |
| `npm run test` (`vitest run`) | **155 files / 3208 tests passed** | 0 |
| `npm run lint` (`eslint`, repository-wide) | **483 problems: 250 errors, 233 warnings** (pre-existing baseline; see below) | **1** |
| `npm run build` (`next build`) | compiled successfully; 79 pages; all new I-8 routes present | 0 |

- **TypeScript:** no diagnostics (exit 0).
- **Full suite:** 155 files, 3208 tests passed — identical to the Stage E run, so no regression was introduced by migration 113 or the verification.
- **Focused suites:** `i8-wp2-postgis-foundation`, `i8-wp3-geofencing`, `i8-wp4-offline-sync`, `i8-wp5-document-safety`, `i8-wp6-logistics-shipments`, `i8-wp7-wp8-stage-e` are all inside the full run.
- **Build:** production build completed, including `/api/logistics/*`, `/api/contracts/[id]/amendments`, `/api/contracts/amendments/[amendmentId]`, `/api/contracts/[id]/recurring`, `/api/negotiations/*`, `/api/recurring/[id]/generate` and `/api/mobile/sync`.
- **Lint:** the repository-wide `npm run lint` gate is **red**, but it is a pre-existing condition. Errors are spread across many untouched legacy files (explicit `any` in older tests, `require()` imports, empty interfaces, `prefer-const`). The I-8 change set contributes **2** of the 250 errors — `src/__tests__/i8-wp3-geofencing.test.ts:23` and `src/__tests__/i8-wp5-document-safety.test.ts:126` — both `@typescript-eslint/no-explicit-any` in test fixtures, consistent with the existing test-file style. The Stage B–E reports' "lint clean" claims applied to selected implementation files, not the repository-wide gate; this report does not repeat that claim.

### 8.2 Evidence classes

- **Static/migration-contract:** tests read the forward-only SQL and assert grants, triggers, indexes, predicates and scope exclusions.
- **Mocked unit/service:** Vitest with mocked Supabase clients; proves wiring, not live I/O.
- **Live catalog/DDL:** executed against dev `cvdggspiudmudbbdkjrc` read-only (plus rolled-back transactions).
- **Live transactional:** role/JWT simulation, duplicate insert, geometry insert, range violation — all rolled back or aborted.
- **Not performed:** authenticated HTTP/RPC execution of the Stage E write paths; real scanner; real GPS ingestion; native mobile outbox; multi-session race.

---

## 9. Defects and discrepancies

| # | Item | Severity | Disposition |
|---|---|---|---|
| 1 | Stage E chronology (files later than migrations) | None | **Resolved** — UTC+02:00 vs UTC (§5) |
| 2 | `anon` EXECUTE on Stage E RPCs (pre-113) | High least-privilege | **Fixed** by 113; independently confirmed (§4) |
| 3 | Five `logistics_schema` trigger functions retain PUBLIC/anon EXECUTE | Low hygiene | **Observation** — trigger-only, empirically non-callable; LA decision (§10) |
| 4 | Seeded booking `eeeeeeee-…` now has a shipment | Low/data | **LA decision** on dev-data retention (§10) |
| 5 | Authenticated E2E write paths not executed in any stage | Operational | **Qualification**, not implementation defect (§11) |
| 6 | Repository-wide `npm run lint` is red: 250 errors / 233 warnings | Baseline / hygiene | Pre-existing across legacy files; I-8 contributes 2 test-file `no-explicit-any` errors. **Disclosed**, not acceptance-blocking; recommend a separate lint-debt task |

No acceptance-blocking defect was found. No new schema/application change was required. The lint result is a repository baseline condition, not an I-8 regression: the full suite and build are green and no implementation file in the I-8 change set produced a lint error.

---

## 10. LA decisions required

1. **Trigger-function privilege hygiene.** Decide whether to author a forward-only follow-up migration revoking `PUBLIC`/`anon` EXECUTE on the five `logistics_schema` trigger functions (and other default-ACL trigger/helper functions). Not exploitable, so optional.
2. **Seeded booking `eeeeeeee-…`.** Decide whether the dev fixture and its reconciled shipment/tracking rows should be retained as representative data or removed before any production data load. This verification did not delete or alter them.
3. **Operational readiness gate.** Decide whether I-8 may be closed as *implementation-accepted* while authenticated E2E and external capabilities (scanner, GPS, mobile) remain outstanding, or whether closure must wait for those.

---

## 11. Limitations and unverified capabilities

Carried forward and re-confirmed:

1. **Authenticated end-to-end** execution of WP-7/WP-8 RPCs and WP-6 shipment APIs was not performed. Unit/mocked/DB-role evidence is not a substitute.
2. **Authenticated offline-sync** with a seeded Driver, fleet, booking and active assignment was not executed.
3. **Native mobile outbox** persistence/recovery/encryption: no native client exists; `OfflineOutbox` is a framework-agnostic library.
4. **WP-1 upload/storage E2E** (real storage write/read) was not executed; transactional document persistence only.
5. **WP-2 real GPS ingestion** into generated geometry was proven by a rolled-back insert, not by the live ingestion route.
6. **WP-5 malware scanning** is not operational: no approved provider is configured; the adapter throws `DocumentScanningUnavailableError` and the DB gate refuses CLEAN without `scanned_at`/`scan_engine`. Unavailable scanning can never yield CLEAN.
7. **WP-3 live border crossing** and **WP-7 border runtime** were not exercised; no crossing rows exist and none were fabricated.
8. **WP-8 amendment/recurring/negotiation lifecycles** were not executed against live business rows.
9. **Multi-session concurrency race** was not simulated; uniqueness was proven by index behavior and a transactional duplicate test.

---

## 12. I-8 closure recommendation

**Implementation acceptance:** WP-1 through WP-8 are **recommended for acceptance** on repository, migration, test and live-database evidence. Migration 113 closes the one material least-privilege defect. The chronology discrepancy is fully explained.

**Operational readiness:** **NOT established.** The unverified items in §11 — authenticated E2E, real scanner, real GPS ingestion, native mobile outbox, and live lifecycle execution — must not be represented as delivered. I-8 should be recorded as *implementation-accepted, operational readiness pending* unless LA explicitly narrows the acceptance definition.

**Explicit statement:** this session made **no** commit, push, deployment, production access, reset, stash, clean, revert, checkout or branch operation. All work remains uncommitted on `main` at HEAD `352e709…`.

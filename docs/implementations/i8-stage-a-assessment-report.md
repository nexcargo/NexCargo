# NEXCARGO — I-8 Stage A Assessment Report

**Increment:** I-8 — PostGIS, Geofencing, GPS & Offline Tracking, Document Safety, Logistics Operations and Remaining Shipment Management
**Assessment type:** Read-only Stage A assessment (repository + live dev-database inspection)
**Repository:** `G:\NexCargo\nexcargov2`
**Branch / HEAD:** `main` / `352e709a1c74c147c4ba8e3eb97eff88d70e6568` (`checkpoint(i7): preserve accepted essential financial operations (WS3)`)
**Dev database:** Supabase `cvdggspiudmudbbdkjrc`
**Assessed:** 2026-12-09
**Deliverable scope:** This document only. No source file, migration, configuration, credential or infrastructure was modified. No database write, provider call, commit, push, deployment, reset, stash or branch switch was performed. Existing uncommitted changes and untracked artifacts were preserved.

**Evidence rule used throughout:** three separate evidence classes are reported and never conflated —
1. **Repository evidence** — code, migrations and documentation actually present at HEAD.
2. **Live-database evidence** — direct read-only introspection of the dev project.
3. **Executed-test evidence** — test suites run by this assessment on 2026-12-09.

Migration filenames are never treated as proof of implementation. A design-time service or enum is not treated as a working capability. A passing unit suite is not treated as operational readiness.

---

## 1. Executive Summary and Readiness

### 1.1 Bottom line

I-8 is **not ready to be declared complete** and **most of its distinctive scope has not been implemented**. The platform already has a solid, well-tested base for three of the six I-8 areas — GPS ingestion (online-only), proof of delivery, and fleet/asset operations — but the four capabilities that define I-8 as an increment are absent or scaffolded:

| I-8 area | State at HEAD | Evidence class |
|---|---|---|
| PostGIS / spatial storage | **Absent** | Live DB: extension and geometry columns absent |
| Geofencing | **Absent** | Repository + live DB: no table, function, index or runtime code |
| GPS tracking | **Partial** — online-only, no offline mode | Repository code + tests |
| Offline tracking / sync | **Absent** — scaffold returns `ERR_4002` | Repository code |
| Document safety | **Partial** — validation/hashing/dedup present; malware scan, immutability and encryption guarantees absent; a schema/repository column mismatch blocks document creation | Repository + live DB |
| Logistics operations | **Not implemented** — `/api/logistics` scaffold; `shipments` table unused | Repository + live DB |
| Remaining shipment management | **Partial** — booking/contract lifecycle works; recurring contracts, negotiation and shipment entity persistence absent | Repository + tests |

### 1.2 Readiness rating

| Dimension | Rating | Rationale |
|---|---|---|
| Functional readiness for I-8 exit condition | **Low (~30%)** | Exit condition — "Required logistics capabilities function reliably across the supported operational workflows" — cannot be met: geofencing, offline tracking and a logistics-operations surface do not function at all. |
| Technical foundation | **Medium–High** | Auth/RLS patterns, tracking state machine, POD lifecycle, fleet CRUD, repository/route layering and test discipline are strong and reusable. |
| Data-layer readiness | **Low** | No PostGIS, no spatial indexes, no geofence/border runtime tables populated, `shipments` unused, document version schema mismatched with its repository. |
| Test readiness | **Medium** | 506 tests across tracking, documents and fleet pass, but no tests exercise offline sync, geofencing, PostGIS, borders or `/api/logistics`. |
| Governance conformance | **High so far** | Stage A performed read-only; I-7 external provider/bank work remains paused. |

### 1.3 Recommendation in one line

**Do not authorize Stage B as a single "finish I-8" package.** Authorize Stage B only for a sequenced, evidence-first programme that first repairs the document-creation schema mismatch, then establishes PostGIS/spatial foundations, then offline sync, then geofencing/border events, then the logistics-operations surface. Section 10 defines the work packages and Section 11 gives the formal recommendation.

---

## 2. Authoritative Requirements and Acceptance Criteria

### 2.1 Roadmap anchor (authoritative)

From `Increment I-1 to I-14 - Revised Roadmap.txt`:

- **Scope:** "PostGIS, geofencing, GPS and offline tracking, document safety, logistics operations and remaining shipment-management capabilities."
- **Exit condition:** "Required logistics capabilities function reliably across the supported operational workflows."

This assessment treats the roadmap text as the governing scope and does not add, remove, reorder or downgrade any requirement.

### 2.2 Derived capability requirements

The following are traceable to the module specifications and ESS documents; each is used in Sections 4–6.

| ID | Requirement | Source |
|---|---|---|
| R-1 | All geospatial data use PostgreSQL **PostGIS**; spatial indexes exist for location fields; geofencing queries use spatial indexes; location history supports indexed historical querying. | ESS-009 §17 |
| R-2 | Geofences and geofence events are represented and evaluated (entry/exit), including border/checkpoint geofences. | MOD-003; ESS-009 §17 |
| R-3 | GPS telemetry ingestion validates coordinates and supports historical query. | MOD-003 §4.5/§7.4 |
| R-4 | Offline-first tracking: mobile clients queue events and synchronise with chronological ordering and server-authoritative conflict resolution. | MOD-003; MOD-008; ESS-009 ownership matrix |
| R-5 | Document safety: immutable version snapshots, status lifecycle, malware/virus validation, encrypted storage, linkage to business entities, access authorization. | MOD-004 §4.2; ESS-009 |
| R-6 | Logistics operations: a functioning operational surface over shipments, assets, milestones and evidence. | MOD-003/014; roadmap |
| R-7 | Remaining shipment management: booking/contract lifecycle, recurring contracts, negotiation, and shipment persistence. | MOD-002 §4.5/§4.6/§4.7 |
| R-8 | Regional/cross-border: regions and corridors, border transitions with tracking continuity, compliance metadata, customs-document validation. | MOD-009 §4–§7 |

### 2.3 Acceptance criteria used by this assessment

A capability is only "Implemented" when all of the following hold: (a) persistence exists in the live database, (b) a runtime code path writes/reads it, (c) authorization/RLS is enforced, and (d) at least one executed test covers it. Otherwise it is "Partial", "Scaffold", or "Absent".

---

## 3. Implementation Inventory

### 3.1 Repository structure (relevant surface)

**Tracking (MOD-003)**
- Services: `gps-ingestion-service.ts`, `pod-submission-service.ts`, `tracking-orchestrator-service.ts`, state machine.
- Repositories: `tracking-record-repository.ts`, `gps-update-repository.ts`, `pod-repository.ts`.
- API: `init`, `[trackingId]`, `events`, `location-history`, `status`, `gps`, `pod`, `pod/[podId]/verify`, `pickup-proof`, `complete`, `all`, `transporter-trips`.
- Tests: 16 test files in the module plus POD/completion suites.

**Documents (MOD-004)**
- State machine, `document-services.ts`, `document-repository.ts`, `nexca-storage.ts`, `document-access.ts`.
- API: `documents` (list/create), `[id]`, `[id]/download`, `[id]/preview`, `upload`.
- Tests: 3 module suites plus `ws05-document-read-authz`.

**Fleet / assets (MOD-014)**
- Asset state machine and services; `fleet-repository.ts`.
- API: `fleet`, `fleet/[fleetId]`, `fleet/vehicles`, `fleet/vehicles/[vehicleId]`, `fleet/drivers`, `fleet/drivers/[driverId]`, `fleet/assignments`.
- Tests: 2 module suites plus `i5-fleet-*`.

**Mobile (MOD-008)**
- Domain enums, entities, advisory services and tests only. **No runtime sync, queue or persistence.**
- API: `mobile/dashboard` (read), `mobile/sync` (**scaffold**).

**Regional / cross-border (MOD-009)**
- Design-time domain enums, entities and advisory services only. **No persistence/API/UI.**

**Booking / contract (MOD-002)**
- Booking and contract state machines, orchestration, offer/listing alignment.
- API: `booking`, `booking/[id]`, `booking/[id]/confirm`, `contracts/[id]/accept`.

**Scaffolds**
- `web/src/app/api/logistics/route.ts` → `GET` returns `ERR_4002` "Logistics API not yet implemented".
- `web/src/app/api/mobile/sync/route.ts` → `POST` returns `ERR_4002` "Mobile sync API not yet implemented".

### 3.2 Migrations

- Repository migrations `001`–`104` are present under `web/src/infrastructure/migrations/`.
- Applied live migrations include booking, payment, settlement, notifications, monitoring, documents (`011_documents_c7_002`), fleets/assets (`012_fleets_and_assets_c7_003`), support/dispute, regional reference (`mod009_regional_reference`), tracking/contract handoff, tracking infrastructure and RPCs.
- **No migration installs PostGIS, creates geometry/geography columns, spatial indexes, geofence tables/functions or border-crossing event tables.**

### 3.3 Live database extensions

Installed: `pg_cron`, `pg_stat_statements`, `pgcrypto`, `plpgsql`, `supabase_vault`, `uuid-ossp`.
**Not installed: `postgis`** (and no `postgis_topology`/`postgis_raster`).

### 3.4 Live data snapshot (dev)

| Object | Rows |
|---|---|
| `bookings` | 5 |
| `contracts` | 1 |
| `shipment_tracking_records` | 1 |
| `tracking_events` | 6 |
| `proof_of_delivery` | 2 |
| `fleets` / `vehicles` / `drivers` / `asset_assignments` | 1 each |
| `gps_location_updates` | 0 |
| `documents` / `document_versions` / `document_linkages` | 0 |
| `shipments` | 0 |
| `regions` | 7 |
| `logistics_corridors` | 3 |
| `cross_border_compliance_records` | 0 |
| `backhaul_opportunities` | 0 |

### 3.5 Live storage

Bucket `nexcargo-documents` exists, **private**, 25 MB limit, created `2026-11-23T10:30:40.778Z`. This resolves the historic PREI6-REC-03 bucket-existence finding at the bucket level; it does not by itself prove per-object policy correctness.

---

## 4. Evidence-Based Status Per Capability

### 4.1 PostGIS and spatial storage — **ABSENT**

**Repository evidence:** No migration installs PostGIS; no SQL references `geometry`, `geography`, `ST_` functions or GiST/SP-GiST spatial indexes. `gps_location_updates` stores `latitude`/`longitude` as numeric columns with btree indexes only on `tracking_id`/`timestamp`.

**Live-DB evidence:** `postgis` is not in `pg_extension`. No `geometry`/`geography` column exists in any schema. No spatial index exists.

**Impact:** ESS-009 §17 is violated. Radius/containment queries, corridor geometry, geofence matching and indexed historical spatial queries cannot be implemented without a schema change.

**Status:** Absent.

### 4.2 Geofencing — **ABSENT**

**Repository evidence:** No geofence table, service, repository, API route, UI or job. Grep across `web/src` (excluding MOD-009 design enums and MOD-008 types) returns no runtime `geofence`/`ST_DWithin`/`ST_Contains` usage. `BORDER_CHECKPOINT` appears only as an enum/timeline label.

**Live-DB evidence:** No geofence or geofence-event table; no trigger or function.

**Impact:** Entry/exit detection, border-crossing geofences and geofence-driven events cannot function.

**Status:** Absent.

### 4.3 GPS tracking (online) — **PARTIAL (working)**

**Repository evidence:**
- `POST /api/tracking/[trackingId]/gps` authenticates, requires an assigned Driver (`resolveDriverAssignment`), validates latitude/longitude presence, then calls `GpsIngestionService`.
- `GpsIngestionService` validates latitude ∈ [-90, 90], longitude ∈ [-180, 180], forces `source: 'GPS'` and `isOffline: false`.
- `GpsUpdateRepository` writes the row and **overwrites the client timestamp with `new Date().toISOString()`**.
- `GET /api/tracking/[trackingId]/location-history` returns history with pagination and `tracking_read` authorization, RLS-scoped.

**Live-DB evidence:** `gps_location_updates` exists with driver-scoped INSERT/SELECT policies and a parent-record read policy; 0 rows.

**Executed tests:** `gps-ingestion` and GPS API suites pass within the 506-test run.

**Gaps:** No client-timestamp preservation; no offline flag; no spatial column; no geofence evaluation; no route/ETA linkage.

**Status:** Partial — online ingestion works; the I-8 GPS requirements around offline and geospatial are unmet.

### 4.4 Offline tracking and synchronisation — **ABSENT**

**Repository evidence:**
- `POST /api/mobile/sync` is a scaffold returning `ERR_4002`.
- `GpsIngestionService` explicitly documents "C7-001 constraint: no offline-first" and forces `isOffline: false`.
- MOD-008 contains only enums/entities/advisory services; no sync queue, conflict resolution or durable outbox.
- No client-side offline queue exists.

**Live-DB evidence:** No offline-event/outbox/queue table.

**Impact:** R-4 is unmet. The roadmap explicitly lists "offline tracking" as I-8 scope.

**Status:** Absent.

### 4.5 Document safety — **PARTIAL, with a blocking defect**

**Working (repository evidence):**
- Upload route: authentication, extension allow-list (PDF, DOCX, XLSX, JPG/JPEG/PNG/TIFF), 25 MB size cap, SHA-256 hashing, dedup by `(file_hash, linked_entity_type, linked_entity_id)`, bucket ensure/create, storage upload, document + linkage insert.
- Contract linkage authorization before insert.
- Private bucket; download/preview routes; `document-access.ts` read authorization; `ws05-document-read-authz` suite passes.
- State machine supports `UPLOADED → VALIDATED | REJECTED`.

**Absent / defective:**
1. **No malware/virus scanning.** Validation is extension/size only; `VALIDATED`/`REJECTED` transitions are never driven by a scanner.
2. **No immutability enforcement.** Live DB has **no triggers** on `documents`, `document_versions`, `proof_of_delivery`, `tracking_events` or `gps_location_updates`. `DocumentRepository.updateStatus` can mutate status without a DB guard. "Immutable version snapshots" is a comment, not a constraint.
3. **Encryption is only the platform default.** No application-level encryption; `fileReference` points at private storage.
4. **Schema/repository mismatch (blocking).** Live `logistics_schema.document_versions` columns are `content_snapshot` (jsonb) and `change_summary` (text). `document-repository.ts` reads/writes `content_data` and `content_change_summary` (e.g. insert at lines ~506–514 and ~1322–1329, mapping at ~311–313, update at ~784–785). Document creation/versioning would fail against the live schema; `documents` has 0 rows so this path has not been exercised in the dev DB.
5. **No OCR/expiry/approval runtime.** Tables exist; no confirmed working flow.
6. **No customs-document validation workflow** integrated with MOD-009.

**Status:** Partial; document creation is effectively broken at the data layer and safety guarantees are unmet.

### 4.6 Logistics operations — **ABSENT (scaffold)**

**Repository evidence:**
- `/api/logistics` returns `ERR_4002`.
- `logistics_schema.shipments` exists in the live DB with `contract_id`, `listing_id`, `status`, pickup/delivery, ETA/actual arrival, driver/vehicle, `border_crossing`, `corridor_id`, audit fields and RLS enabled.
- No repository, service, route or UI reads/writes `shipments`; 0 rows.
- The Transporter "operations" UI (`transporter/operations`) is composed from bookings + tracking records + fleet assignments, not from a shipment entity.

**Status:** Absent. The table is latent schema, not a capability.

### 4.7 Fleet and asset operations — **IMPLEMENTED (base)**

**Repository evidence:** Fleet, vehicle, driver and assignment CRUD routes exist with session-scoped/RLS-enforced ownership, write guards and state machine/services.

**Live-DB evidence:** 1 row in each table; RLS enabled.

**Executed tests:** `mod-014` suites and `i5-fleet-*` pass.

**Status:** Implemented for base CRUD/assignment; see risk R-8 in §5 for the `shipments` disconnect.

### 4.8 POD and tracking lifecycle — **IMPLEMENTED (strong)**

**Repository evidence:** POD submission validates signature reference, ≥1 photo, delivery GPS; verification route; completion route delegates to `complete_contract_with_tracking` after verification; `atomic_tracking_complete`, `atomic_tracking_status_update` RPCs exist.

**Executed tests:** POD submission/verification, completion invariant, mutation security and state-machine suites pass.

**Status:** Implemented. This is a reusable foundation for I-8, not a gap.

### 4.9 Remaining shipment management (MOD-002) — **PARTIAL**

**Working:** booking creation/confirmation, contract acceptance (atomic accept + tracking init), offer/listing alignment, state machines, RLS.

**Absent:** Recurring contracts (MOD-002 §4.6 parent/child listings), negotiation thread (§4.5), contract amendment, shipment entity persistence, and a "one confirmed booking per shipment" invariant enforced against a dedicated shipment record.

**Status:** Partial.

### 4.10 Regional / cross-border (MOD-009) — **DESIGN-ONLY**

**Repository evidence:** Rich domain enums, entities and advisory services; no repository, API, UI or job. No runtime use of border checkpoints or corridor assignment.

**Live-DB evidence:** `regions` 7 rows, `logistics_corridors` 3 rows, `cross_border_compliance_records` 0 rows, `backhaul_opportunities` 0 rows; RLS enabled.

**Status:** Absent as a runtime capability; reference data seeded only.

---

## 5. Gaps, Dependencies and Risks

### 5.1 Gap register

| ID | Gap | Severity | Blocks |
|---|---|---|---|
| G-01 | PostGIS not installed; no geospatial columns or spatial indexes | Critical | R-1, R-2, corridor/geofence/Border |
| G-02 | No geofence model, evaluation or events | Critical | R-2 |
| G-03 | Offline sync scaffold; GPS forced online; client timestamp discarded | Critical | R-4 |
| G-04 | No malware scanning; no DB immutability triggers; status mutable | High | R-5 |
| G-05 | `document_versions` column mismatch (`content_snapshot` vs `content_data`) blocks document create/version | Critical (functional bug) | R-5, document workflows |
| G-06 | `/api/logistics` scaffold; `shipments` table unused | Critical | R-6 |
| G-07 | No border-crossing event persistence or compliance workflow | High | R-8 |
| G-08 | Recurring contracts, negotiation, amendment, shipment entity absent | Medium | R-7 |
| G-09 | No I-8-specific tests for PostGIS, geofence, offline, borders or logistics API | High | Verification of exit condition |
| G-10 | `gps_telemetry` legacy table is deny-all and unused; risk of dual sources | Low | Data hygiene |

### 5.2 Dependencies

- **PostGIS must precede geofencing and corridor geometry.** Geofence evaluation depends on spatial columns and indexes.
- **Offline sync depends on a server-authoritative ordering/conflict model**, which in turn depends on preserving client timestamps (currently overwritten).
- **Logistics operations depends on the `shipments` entity** having a repository/service and being populated from confirmed contracts.
- **Border events depend on both geofencing and MOD-009 corridor/reference data.**
- **Document immutability depends on DB triggers**, not application code alone.
- **Customs-document validation depends on MOD-004 document linkage + MOD-009 compliance profiles.**

### 5.3 Risks

| ID | Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|---|
| RK-1 | Installing PostGIS on the hosted dev/prod DB may require extension approval or downtime | Medium | High | Verify `CREATE EXTENSION` rights in Stage B; plan migration ordering and lock windows |
| RK-2 | Backfilling geometry from numeric lat/long can produce invalid or out-of-range points | Medium | Medium | Validate ranges, use `ST_MakePoint(long, lat)` (lon first), reject nulls |
| RK-3 | Offline sync can create duplicate/out-of-order events | High | High | Idempotency keys, monotonic sequence, server-authoritative conflict resolution |
| RK-4 | Document version bug may be masked by zero documents; first real upload fails | High | High | Repair schema/repository alignment before any document workflow work |
| RK-5 | Enabling DB immutability triggers may break legitimate status transitions | Medium | Medium | Scope triggers to snapshot tables; allow status via controlled RPC |
| RK-6 | `shipments` entity duplicates `bookings`/`contracts` semantics | Medium | Medium | Define single source of truth and link, do not fork lifecycle |
| RK-7 | Spatial indexes on large GPS history may be costly | Low | Medium | Index only geometry + time; partition/retention policy |
| RK-8 | Fleet assignments reference tracking, not shipments, creating an operational disconnect | Medium | Medium | Reconcile assignment scope to shipment/tracking model in Stage B |

---

## 6. Minimum Work in Dependency Order

The smallest coherent path to the I-8 exit condition, in strict dependency order:

1. **Repair document version schema alignment (G-05).** Align repository to `content_snapshot`/`change_summary` (or add a compatible migration) and add a regression test. This is a prerequisite for any document-safety work and is low-risk.
2. **Install PostGIS and add spatial storage (G-01).** Enable extension; add geometry columns (e.g. `gps_location_updates.location`, corridor/region geometry) with GiST indexes; backfill from numeric coordinates; keep numeric columns for compatibility.
3. **Establish geofence model and evaluation (G-02).** Geofence table with geometry + metadata; entry/exit evaluation on GPS ingest; event emission.
4. **Implement offline sync (G-03).** Durable client outbox contract, sync endpoint with chronological ordering, idempotency and server-authoritative conflict resolution; preserve client timestamp with server receipt time.
5. **Enforce document safety (G-04).** Malware-scan hook/state transitions, DB immutability triggers on version/POD/event tables, encrypted/private storage policy verification.
6. **Implement logistics operations and `shipments` (G-06).** Repository/service/API/UI over the existing `shipments` table, populated from confirmed contracts; replace the `/api/logistics` scaffold.
7. **Add border/corridor runtime and compliance workflow (G-07).** Persist border-crossing events, link to tracking segments/corridors, surface compliance records.
8. **Complete remaining shipment management (G-08).** Recurring contracts, negotiation thread, amendment, and the one-confirmed-booking invariant.
9. **Add I-8 test coverage and verification (G-09).** Spatial, geofence, offline, document-immutability, logistics and border tests.

Steps 1 and 2 are independently safe and should start Stage B. Steps 3–8 are sequential where dependencies require; step 9 runs alongside each.

---

## 7. Verification and Test Plan

### 7.1 Evidence already executed (2026-12-09)

| Check | Command | Result |
|---|---|---|
| Type check | `npx tsc --noEmit` | **Exit 0** (clean) |
| Relevant unit suites | `npx vitest run src/modules/mod-003-tracking src/modules/mod-004-documents src/modules/mod-014-fleet-assets src/__tests__/ws05-document-read-authz.test.ts` | **23 files / 506 tests passed** |
| Branch/HEAD | `git status`, `git rev-parse HEAD` | `main` / `352e709…` |
| Working tree | `git status --short` | 82 entries (modified + untracked) preserved |

Note: the 506-test run does **not** cover PostGIS, geofencing, offline sync, border events, `/api/logistics`, or document-version persistence.

### 7.2 Required verification per capability

| Capability | Verification |
|---|---|
| PostGIS | Migration applies on a clean DB; `postgis` present; geometry columns and GiST indexes exist; spatial query returns correct rows; numeric/geometry consistency check. |
| Geofencing | Unit tests for point-in-polygon and entry/exit transitions; integration test emitting an event on GPS ingest; border-checkpoint scenario. |
| GPS online | Existing tests remain green; client timestamp preserved; out-of-range rejection. |
| Offline sync | Queue replay in order; duplicate suppression; conflict resolution test; offline flag persisted; reconnect sync test. |
| Document safety | Upload known-bad file rejected; immutability trigger blocks UPDATE/DELETE on version/POD rows; status change only via allowed path; document create persists a version (regression for G-05). |
| Logistics operations | `GET /api/logistics` returns real data; shipment created from confirmed contract; authorization/RLS scoping. |
| Border/corridor | Border transition recorded; tracking continuity across segments; compliance record linked. |
| Shipment management | Recurring parent/child generation; negotiation lifecycle; amendment; single confirmed booking. |
| Regression | Full `vitest run`, `tsc --noEmit`, lint, and RLS policy verification. |

### 7.3 Acceptance gate for I-8 exit

I-8 may be declared complete only when: every capability in §2.2 has live persistence + runtime path + RLS + executed test; the full suite and type check pass; and a live end-to-end workflow (booking → contract → tracking → GPS → geofence/border → POD → document) succeeds on the dev project.

---

## 8. Affected Files, Migrations, DB Objects and Services

### 8.1 Likely new migrations (Stage B)

- PostGIS enablement + geometry columns + GiST indexes on GPS/corridor/region.
- Geofence and geofence-event tables/functions.
- Offline sync outbox/queue + idempotency.
- Document immutability triggers and status-transition guard.
- `shipments` repository support / constraints (or reconciliation with bookings/contracts).
- Border-crossing event and compliance-record runtime tables/functions.
- Recurring contract / negotiation / amendment tables.

### 8.2 Files likely touched

- `web/src/infrastructure/migrations/*` (new numbered migrations).
- `web/src/modules/mod-003-tracking/**` — GPS ingestion/repository, geofence evaluation, sync.
- `web/src/modules/mod-004-documents/infrastructure/repositories/document-repository.ts` — version column alignment and immutability handling.
- `web/src/modules/mod-004-documents/**` — scanner hook, safety services.
- `web/src/modules/mod-009-*` — runtime repositories/services for corridors/borders.
- `web/src/modules/mod-008-mobile/**` and `web/src/app/api/mobile/sync/route.ts` — offline sync.
- `web/src/app/api/logistics/route.ts` — replace scaffold.
- `web/src/modules/mod-014-fleet-assets/**` — shipment/assignment reconciliation.
- `web/src/modules/mod-002-booking/**` — recurring/negotiation/amendment.
- Tests under each module and `web/src/__tests__/`.

### 8.3 DB objects affected

`gps_location_updates`, `shipment_tracking_records`, `tracking_events`, `proof_of_delivery`, `documents`, `document_versions`, `document_linkages`, `shipments`, `regions`, `logistics_corridors`, `cross_border_compliance_records`, `asset_assignments`, `fleets`, `vehicles`, `drivers`, `gps_telemetry` (retire/merge decision).

---

## 9. Out of Scope for I-8

Explicitly excluded from this increment (do not implement or modify):

- I-7 external payment-provider and bank integrations (remain paused).
- I-9+ consumer-facing and later-increment capabilities.
- Any production deployment, credential rotation or infrastructure change.
- Any schema change that redefines, removes or downgrades I-1 to I-14 requirements.
- Speculative AI/route-optimisation features (MOD-009 is explicitly advisory/non-optimising).
- Legal execution of customs or compliance decisions (MOD-009 neutrality rule).

---

## 10. Recommended Stage B Work Packages

Complexity: **S** ≤ ~1 day, **M** ~2–4 days, **L** ~1–2 weeks (engineering estimate, not a commitment).

| WP | Work package | Scope | Complexity | Depends on |
|---|---|---|---|---|
| WP-1 | Document version schema repair | Align repository to `content_snapshot`/`change_summary`; regression test; verify upload creates v1 | **S** | — |
| WP-2 | PostGIS foundation | Enable extension; geometry columns; GiST indexes; backfill; spatial query test | **M** | WP-1 (safe parallel) |
| WP-3 | Geofence engine | Geofence + event tables; point-in-polygon/entry-exit; GPS-ingest integration; tests | **L** | WP-2 |
| WP-4 | Offline sync | Outbox/queue; `/api/mobile/sync`; ordering, idempotency, conflict resolution; client timestamp preservation; tests | **L** | WP-3 (for geofence-aware sync) |
| WP-5 | Document safety hardening | Malware-scan hook/state transitions; DB immutability triggers; storage policy verification; tests | **M** | WP-1 |
| WP-6 | Logistics operations + shipments | Shipment repository/service/API/UI; populate from confirmed contracts; replace `/api/logistics` scaffold; tests | **L** | WP-2 (corridor/geo fields) |
| WP-7 | Border/corridor runtime | Border-crossing events; corridor linkage; compliance records; tracking continuity; tests | **M** | WP-3, WP-6 |
| WP-8 | Remaining shipment management | Recurring contracts, negotiation, amendment, one-confirmed-booking invariant; tests | **M** | WP-6 |
| WP-9 | I-8 verification | End-to-end workflow on dev; full suite, tsc, lint, RLS checks; evidence report | **M** | WP-1…WP-8 |

**Sequencing:** WP-1 and WP-2 first (independent, low risk). Then WP-3 and WP-5 in parallel. Then WP-4. Then WP-6. Then WP-7 and WP-8. WP-9 last.

---

## 11. Implementation-Authorization Recommendation

**Recommendation: Conditionally authorize Stage B, not as a single I-8 completion package, but as the sequenced work packages in Section 10.**

Specifically:

- **Authorize immediately:** **WP-1** (document version schema repair) and **WP-2** (PostGIS foundation). These are low-risk, independently verifiable, and unblock the rest. WP-1 fixes a live functional defect discovered during Stage A.
- **Authorize on WP-1/WP-2 success:** WP-3, WP-5, WP-4, WP-6.
- **Authorize after WP-3 + WP-6:** WP-7, WP-8.
- **Require WP-9** before any I-8 completion declaration.
- **Do not authorize** any I-7 external provider/bank work, production access, or out-of-scope items in Section 9.

**Why not authorize I-8 as "ready":** the increment's defining capabilities — PostGIS, geofencing, offline tracking, document safety enforcement, logistics operations — are absent or scaffolded. Declaring readiness now would downgrade the roadmap. The existing tracking, POD and fleet foundations are strong and should be reused rather than rebuilt.

**Why Stage B can proceed:** the codebase is healthy (`tsc` clean, 506 relevant tests green), the gaps are well-bounded, and the minimum work has a clear dependency order. The principal unresolved risk is PostGIS enablement permissions on the hosted database, which WP-2 must confirm as its first step.

---

*End of I-8 Stage A Assessment Report. No source, migration, configuration or database state was modified by this assessment.*

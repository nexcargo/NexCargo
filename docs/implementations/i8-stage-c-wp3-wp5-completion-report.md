# NEXCARGO — I-8 Stage C: WP-3 + WP-5 Completion Report

**Increment:** I-8 — PostGIS, geofencing, GPS/offline tracking, document safety, logistics operations
**Authorization:** LA-approved Stage C, WP-3 and WP-5 only
**Repository:** `G:\NexCargo\nexcargov2`
**Branch / HEAD at start and end:** `main` / `352e709a1c74c147c4ba8e3eb97eff88d70e6568`
**Environment:** Development only (Supabase `cvdggspiudmudbbdkjrc`)
**Completed:** 2026-12-09
**Scope boundary:** WP-3 and WP-5 only. WP-4, WP-6, WP-7, WP-8 and WP-9 were not started.

**Evidence rule:** implemented, unit-tested (mocked), static-test, live-database-verified, blocked and deferred capabilities are reported separately. WP-1/WP-2 results were treated as accepted and were not reopened.

---

## 1. Starting Git State and Preservation

| Check | Result |
|---|---|
| Branch | `main` |
| HEAD | `352e709a1c74c147c4ba8e3eb97eff88d70e6568` |
| Checkpoint object | present, commit |
| Working-tree entries before Stage C | 88 (83 original + WP-1/WP-2 accepted work) |
| WP-1/WP-2 artifacts | present before any Stage C change |
| Material baseline difference | none |

All pre-existing modified and untracked files were preserved. No reset, stash, clean, revert, branch switch, commit, push or deployment was performed. The accepted WP-1/WP-2 changes and the four accepted Stage B artifacts remain untouched except where WP-5 legitimately extends the document repository/entity model.

---

## 2. Governing Requirements Used to Define Scope

- **MOD-003 §4.8 / §5 / §8:** border detection is triggered by geofencing; a border crossing has `borderEventId`, `trackingId`, `borderPostId`, entry/exit timestamps, configurable `geofenceRadius` (default 5 km) and `notificationSent`; duplicate events for the same crossing are prevented; border crossing becomes a shipment milestone.
- **MOD-003 §4.5 / §7.4:** GPS ingestion is append-only and assignment-scoped; latitude/longitude are the source of truth.
- **MOD-004 §4.1 / §5 / §7.1–§7.4:** documents are scanned for malware before acceptance; scan lifecycle is UPLOADED (scan pending) → VALIDATED (scan passed) → ACTIVE/REVIEW → SIGNED/APPROVED; approved/signed documents and document versions are immutable; document versions are immutable snapshots and changes create a new version.
- **I-8 roadmap / Stage C authorization:** smallest reliable geofencing and document-safety capability; no new GPS pipeline, no offline sync, no corridor processing, no logistics APIs, no worker fleet, no unapproved scanning provider, no RLS weakening.
- **WP-2 foundation:** PostGIS 3.3.7, generated `gps_location_updates.location` (`geometry(Point,4326)`, longitude = X, latitude = Y) and GiST index.

---

## 3. WP-3 — Geofencing

### 3.1 Implemented data model

Migration `106_i8_wp3_geofencing.sql` adds:

- `logistics_schema.geofences`
  - `geofence_id` (business id), `name`, `border_post_id`
  - `center geometry(Point,4326)` (longitude = X, latitude = Y)
  - `radius_meters` default **5000**, constrained `> 0 and <= 100000`
  - `is_active`, `created_by`, timestamps
  - GiST index `idx_geofences_center_gist`
- `logistics_schema.border_crossing_events`
  - `border_event_id`, `tracking_id` → `shipment_tracking_records`, `geofence_id`
  - `entry_timestamp`, `exit_timestamp`, `geofence_radius`, `notification_sent`
  - unique partial index `uq_border_crossing_open (tracking_id, geofence_id) WHERE exit_timestamp IS NULL`
  - tracking/history index

This is the governing **border-post centre + radius** model, not a speculative region/corridor polygon abstraction.

### 3.2 Evaluation and duplicate prevention

`public.evaluate_geofences(p_tracking_id, p_latitude, p_longitude)` is a `SECURITY DEFINER` function with an explicit safe `search_path`:

1. Rejects null/out-of-range coordinates (`INVALID_COORDINATES`).
2. Authorizes the caller as the Driver assigned to that tracking record (same `asset_assignments`/`drivers` predicate as the existing GPS INSERT policy), unless invoked by `service_role`. Unassigned callers receive `FORBIDDEN`.
3. Builds `ST_SetSRID(ST_MakePoint(longitude, latitude), 4326)`.
4. Closes open crossings no longer within `ST_DWithin(center::geography, point::geography, radius_meters)` and appends `BORDER_CHECKPOINT_EXITED` to `tracking_events`.
5. Opens crossings for containing active geofences with no open row and appends `BORDER_CHECKPOINT_REACHED` to `tracking_events`.
6. Uses `ON CONFLICT (tracking_id, geofence_id) WHERE exit_timestamp IS NULL DO NOTHING` plus `GET DIAGNOSTICS ROW_COUNT` so concurrent/repeated GPS updates cannot create duplicate events or duplicate milestones.

### 3.3 GPS ingestion integration

`GpsIngestionService.ingest()` still validates and persists through the existing `GpsUpdateRepository` (no second pipeline). After persistence it calls `evaluate_geofences` with the same tracking id/latitude/longitude. Evaluation is deliberately best-effort after persistence: valid telemetry is never discarded if geofence processing is temporarily unavailable, and the evaluation is idempotent so the next update reconstructs state.

### 3.4 Live verification (transactional, rolled back)

Executed against the live development database with a real existing tracking record, driver and active assignment, and simulated authenticated driver claims:

| Check | Result |
|---|---|
| Enter known geofence | `entered` contains `i8-wp3-test` |
| Repeat inside | `entered: []`, `exited: []` — no duplicate |
| Exit to far point | `exited` contains the geofence |
| Repeat outside | `entered: []`, `exited: []` — no duplicate |
| Re-enter | a second legitimate entry event |
| Final counts | 2 events total, 1 open, 1 closed; 2 `BORDER_CHECKPOINT_REACHED`, 1 `BORDER_CHECKPOINT_EXITED` |
| Boundary | point ~4.8 km away = inside; ~5.2 km away = outside (`ST_DWithin` on geography) |
| Wrong user | `FORBIDDEN: geofence evaluation requires an assigned Driver...` |
| Invalid latitude 91 | `INVALID_COORDINATES: ...` |
| RLS — booking party | 1 active geofence visible, 2 border events visible |
| RLS — unrelated user | 1 active geofence visible, **0 border events visible** |

After `ROLLBACK`: `geofences = 0`, `border_crossing_events = 0`; pre-existing `tracking_events = 6` unchanged. No residual Stage C data.

---

## 4. WP-5 — Document Safety Hardening

### 4.1 Implemented scan lifecycle

Migration `107_i8_wp5_document_safety.sql` adds to `logistics_schema.documents`:

| Column | Definition |
|---|---|
| `scan_status` | `varchar(20) NOT NULL DEFAULT 'PENDING'`, check `PENDING / CLEAN / REJECTED / ERROR` |
| `scan_engine` | adapter identifier |
| `scanned_at` | verdict timestamp |
| `scan_details` | structured `jsonb` (non-secret) |

`document_scan_audit` is an append-only audit table populated by trigger on document insert and every `scan_status` transition. RLS exposes it only to governance roles and document parties/owner; direct writes are not permitted.

### 4.2 Trust and immutability at the database boundary

- **`enforce_document_scan_gate`:** a document may enter `VALIDATED`, `ACTIVE`, `APPROVED` or `SIGNED` only with `scan_status = 'CLEAN'`. A `CLEAN` verdict also requires `scanned_at` and `scan_engine`. Otherwise `DOCUMENT_SCAN_REQUIRED` / `DOCUMENT_SCAN_EVIDENCE_REQUIRED`.
- **`enforce_document_immutability`:** once a document is `APPROVED` or `SIGNED`, its identity and content references (`document_id`, type, linkage, file reference, file hash, creator) are locked.
- **`enforce_document_version_immutability`:** `document_versions` is append-only; `UPDATE` and `DELETE` are rejected with `DOCUMENT_VERSION_IMMUTABLE`.

### 4.3 Application boundary

- `infrastructure/security/document-scanner.ts`: bounded `DocumentScanner` interface. The only configured implementation is **explicitly unavailable** and throws `DocumentScanningUnavailableError`; it never fakes a clean verdict.
- Upload route (`POST /api/documents/upload`):
  - still authorizes via `assertApiAuthorization` and the existing contract authorization;
  - persists through the corrected WP-1 repository;
  - after a **new** document is accepted, invokes the scanner adapter;
  - with no provider, logs that the document remains `PENDING` and unavailable for download.
- Download and preview routes:
  - still enforce RBAC and `verifyDocumentAccess` (owner/party/linkage model);
  - now additionally require `scan_status = 'CLEAN'` before any signed URL is issued;
  - `PENDING`, `REJECTED` and `ERROR` return HTTP 409 with `ERR_1005`.
- Repository `recordScanResult()` persists CLEAN/REJECTED/ERROR with engine/time; CLEAN maps the document to `VALIDATED`, REJECTED maps to `REJECTED`. The DB triggers independently enforce the same rules.
- The WP-1 `content_snapshot` / `change_summary` / business-id correction is preserved.

### 4.4 Live verification (transactional, rolled back)

| Check | Result |
|---|---|
| New document defaults | `scan_status = PENDING`, `status = UPLOADED`, 1 audit row |
| Set `ACTIVE` without scan | `DOCUMENT_SCAN_REQUIRED` |
| Set `CLEAN` without evidence | `DOCUMENT_SCAN_EVIDENCE_REQUIRED` |
| Invalid scan status | check-constraint rejection |
| Record CLEAN with engine/time | accepted; `status = VALIDATED`; 2 audit rows |
| Update a document version | `DOCUMENT_VERSION_IMMUTABLE` |
| Delete a document version | `DOCUMENT_VERSION_IMMUTABLE` |
| Approve document, then change file hash | `DOCUMENT_IMMUTABLE` |
| Final state | `scan_status = CLEAN`, `status = APPROVED`, original hash retained, 1 version, 2 audit rows |

After `ROLLBACK`: `documents = 0`, `document_versions = 0`, `document_scan_audit = 0`. No residual test data.

### 4.5 Scanning capability status

**Not operational.** No approved scanner/provider, execution environment or credentials exists in this environment. Upload remains fail-closed: files are stored as `PENDING`, are not downloadable, and cannot become trusted. This is a real external dependency, not a simulated success.

---

## 5. Exact Files and Migrations Changed

### New files

| File | Purpose |
|---|---|
| `web/src/infrastructure/migrations/106_i8_wp3_geofencing.sql` | WP-3 geofences, border events, RLS, evaluator function |
| `web/src/infrastructure/migrations/107_i8_wp5_document_safety.sql` | WP-5 scan lifecycle, audit, trust gate, immutability |
| `web/src/modules/mod-004-documents/infrastructure/security/document-scanner.ts` | Fail-closed scanning adapter boundary |
| `web/src/modules/mod-004-documents/infrastructure/security/document-scan-policy.ts` | Download scan policy/helpers |
| `web/src/__tests__/i8-wp3-geofencing.test.ts` | WP-3 integration + migration-contract tests |
| `web/src/__tests__/i8-wp5-document-safety.test.ts` | WP-5 adapter/policy/route/migration tests |

### Modified files

| File | Change |
|---|---|
| `web/src/modules/mod-003-tracking/application/services/gps-ingestion-service.ts` | Invoke geofence evaluation after GPS persistence |
| `web/src/modules/mod-004-documents/domain/types/entities.ts` | Add optional scan lifecycle fields to `Document` |
| `web/src/modules/mod-004-documents/infrastructure/repositories/document-repository.ts` | Map scan fields; add `recordScanResult()` |
| `web/src/app/api/documents/upload/route.ts` | Fail-closed post-upload scanning boundary |
| `web/src/app/api/documents/[id]/download/route.ts` | Require CLEAN verdict before signed URL |
| `web/src/app/api/documents/[id]/preview/route.ts` | Require CLEAN verdict before signed URL |

### Applied migrations (development)

| Version | Name |
|---|---|
| `20261209111506` | `i8_wp3_geofencing` |
| `20261209111543` | `i8_wp5_document_safety` |

Privilege grants for `authenticated` on the new tables are included in both migration files and are present in the development database: `geofences` has SELECT/INSERT/UPDATE/DELETE (policy-restricted), `border_crossing_events` has SELECT only, and `document_scan_audit` has SELECT only. `execute` is granted only to `authenticated`/`service_role` on `evaluate_geofences`; direct client write policies on `border_crossing_events` do not exist.

---

## 6. RLS, Authorization and Data-Integrity Evidence

- **Geofences:** RLS enabled; authenticated users may read active geofences; ADMIN/SUPER_ADMIN may manage them; no party-wide write grant.
- **Border events:** RLS enabled; `SELECT` limited to governance roles, booking parties and the assigned Driver; no `INSERT/UPDATE/DELETE` policy — writes occur only through the `SECURITY DEFINER` evaluator after the assignment check.
- **Driver boundary:** evaluator repeats the existing GPS INSERT assignment predicate and rejects unassigned callers (`FORBIDDEN`), verified live.
- **Tenant/party isolation:** live RLS check showed booking parties see their 2 events and an unrelated user sees 0.
- **Document scan audit:** RLS enabled; read limited to governance/document parties; audit rows appended by trigger.
- **Document trust gate:** live verification proved `ACTIVE`/trusted transitions fail without a CLEAN verdict.
- **Document/version immutability:** live verification proved version `UPDATE`/`DELETE` and approved-document content mutation are rejected at the database, not only in application code.
- **Application authorization preserved:** upload/download/preview still run `assertApiAuthorization` and `verifyDocumentAccess`; the scan gate is additive, not a replacement for ownership/linkage checks.

---

## 7. Tests, Commands, Results and Exit Codes

Commands run from `G:\NexCargo\nexcargov2\web`.

| Command | Result | Exit |
|---|---|---|
| `npx tsc --noEmit` | no diagnostics | **0** |
| `npx vitest run src/__tests__/i8-wp3-geofencing.test.ts src/__tests__/i8-wp5-document-safety.test.ts` | **2 files / 29 tests passed** | **0** |
| `npx vitest run src/modules/mod-003-tracking src/modules/mod-004-documents src/__tests__/ws05-document-read-authz.test.ts src/__tests__/i8-wp3-geofencing.test.ts src/__tests__/i8-wp5-document-safety.test.ts` | **23 files / 466 tests passed** | **0** |
| `npx vitest run` (full suite) | **152 files / 3166 tests passed** | **0** |
| `npm run build` (`next build`) | production build completed; API routes compiled | **0** |

### Evidence classes

- **Static tests:** the migration-contract portions of both new suites read the SQL files and assert spatial shape, trust/immutability triggers, RLS policies, duplicate guards and scope exclusions. They are not live-database proof.
- **Mocked unit tests:** GPS ingestion integration uses a mocked Supabase client; document route tests use mocked repository/auth/storage. They prove wiring, not live storage/HTTP.
- **Live transactional tests:** WP-3 and WP-5 behaviour recorded in §3.4 and §4.4 was executed against the development database and rolled back.
- **Not tested live:** actual malware-scan execution (no provider) and a full HTTP request through a real driver session.

---

## 8. External Dependencies and Unverified Capabilities

1. **Malware scanning provider — missing.** No approved provider, credentials or execution environment. Uploads remain `PENDING` and non-downloadable. This is the only external blocker, and it is correctly fail-closed.
2. **Existing documents (0 in development):** if any existed, their default `PENDING` state would block download until a real scan. A rescan/backfill path will be needed once a provider is approved. This is intentional security behaviour, not a regression in code paths.
3. **Notification delivery:** `notification_sent` remains `false`; notification transport is outside WP-3 scope.
4. **Corridor/region polygons, border workflows, offline sync:** deferred by authorization.
5. **Geofence maintenance API/UI:** not implemented; geofences are stored and can be managed by ADMIN/SUPER_ADMIN through the database/RLS boundary. No new logistics endpoint was added.
6. **Best-effort evaluation:** geofence evaluation runs after GPS persistence and logs failures rather than discarding telemetry. Idempotency makes the next successful update self-healing.

---

## 9. Final Git Status and Preservation

- HEAD unchanged: `352e709a1c74c147c4ba8e3eb97eff88d70e6568`
- Branch unchanged: `main`
- Working-tree entries: **99** (88 baseline + 11 new Stage C entries)
- Intended Stage C changes:
  - `M web/src/app/api/documents/[id]/download/route.ts`
  - `M web/src/app/api/documents/[id]/preview/route.ts`
  - `M web/src/app/api/documents/upload/route.ts`
  - `M web/src/modules/mod-003-tracking/application/services/gps-ingestion-service.ts`
  - `M web/src/modules/mod-004-documents/domain/types/entities.ts`
  - `M web/src/modules/mod-004-documents/infrastructure/repositories/document-repository.ts` (already a WP-1 modified entry; extended by WP-5)
  - `?? web/src/modules/mod-004-documents/infrastructure/security/` (scanner + policy)
  - `?? web/src/__tests__/i8-wp3-geofencing.test.ts`
  - `?? web/src/__tests__/i8-wp5-document-safety.test.ts`
  - `?? web/src/infrastructure/migrations/106_i8_wp3_geofencing.sql`
  - `?? web/src/infrastructure/migrations/107_i8_wp5_document_safety.sql`
  - `?? docs/implementations/i8-stage-c-wp3-wp5-completion-report.md`

Of these, 11 are new working-tree entries relative to baseline; `document-repository.ts` was already modified by WP-1 and was further extended for WP-5. Counts verified: 75 modified + 24 untracked = 99.

The two WP-1/WP-2 modified files and all other pre-existing modified/untracked files remain preserved. No commit, push, branch operation or deployment was performed.

---

## 10. Acceptance Recommendations

### WP-3 — Geofencing: **recommend acceptance**

The smallest governing model is implemented and live-verified: centre/radius PostGIS geofences, assignment-scoped evaluation on the existing GPS path, duplicate-safe entry/exit events, tracking milestones, tenant/party RLS isolation, invalid-coordinate rejection and no direct client write path. All WP-3 tests pass.

### WP-5 — Document Safety Hardening: **recommend acceptance with a recorded external dependency**

Scan lifecycle, DB trust gate, audit trail, version append-only enforcement, approved/signed immutability and download fail-closed gating are implemented, tested and live-verified. The only unverified capability is actual malware scanning execution: no approved provider exists, so documents remain `PENDING` and non-downloadable. This is an explicit external dependency, not an operational claim.

**Stopped after WP-3 and WP-5. No further I-8 work package was started; WP-4 and WP-6+ require separate LA authorization.**

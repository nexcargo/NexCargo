# NEXCARGO — I-8 Stage B: WP-1 + WP-2 Completion Report

**Increment:** I-8 — PostGIS, geofencing, GPS/offline tracking, document safety, logistics operations
**Authorization:** LA-approved Stage B, WP-1 and WP-2 only
**Repository:** `G:\NexCargo\nexcargov2`
**Branch / HEAD at start and end:** `main` / `352e709a1c74c147c4ba8e3eb97eff88d70e6568`
**Environment:** Development only (Supabase `cvdggspiudmudbbdkjrc`)
**Completed:** 2026-12-09
**Scope boundary:** WP-1 and WP-2 only. No WP-3 work (geofencing, offline sync, border events, logistics API) was started.

**Evidence rule:** verified implementation, database mutation, read-only inspection and unit-test evidence are reported separately. Assumptions are marked as such.

---

## 1. Starting Git State and Checkpoint

| Check | Result |
|---|---|
| Branch | `main` |
| HEAD | `352e709a1c74c147c4ba8e3eb97eff88d70e6568` |
| Checkpoint object | present, commit, `checkpoint(i7): preserve accepted essential financial operations (WS3)` |
| Working-tree entries before work | 83 (75 modified, 8 untracked) |
| Material safety concern | none |

All pre-existing modified and untracked files were preserved. No reset, stash, clean, revert, branch operation, commit or push was performed.

**Dependency resolution (WP-1 vs WP-2):** repository and database evidence show the two packages are disjoint — WP-1 touches only `mod-004-documents`; WP-2 touches only the GPS schema/migration. There is no real dependency. They were still executed **sequentially (WP-1 first, then WP-2)** as instructed for uncertain cases.

---

## 2. Files and Migrations Changed

| File | Change |
|---|---|
| `web/src/modules/mod-004-documents/infrastructure/repositories/document-repository.ts` | WP-1: aligned version reads/writes with the live schema; supplied required business ids on create paths |
| `web/src/modules/mod-004-documents/__tests__/documents-api-route.test.ts` | WP-1: +4 focused regression tests (119 lines) |
| `web/src/infrastructure/migrations/105_i8_wp2_postgis_foundation.sql` | WP-2: new forward-only PostGIS foundation migration |
| `web/src/__tests__/i8-wp2-postgis-foundation.test.ts` | WP-2: 6 migration-contract / spatial-shape tests |

No unrelated ESLint, package or historical-report file was touched. (`web/package.json` and `web/package-lock.json` were already modified before this work and remain untouched.)

---

## 3. WP-1 — Document Version Schema Repair

### 3.1 Problem confirmed

Live `logistics_schema.document_versions` defines `content_snapshot` (jsonb) and `change_summary` (text). The repository instead read and wrote `content_data` and `content_change_summary`. Additionally, the live schema requires non-null business ids with no defaults (`version_id`, `linkage_id`, `expiry_record_id`) that the creation path did not supply. A real document upload would therefore have failed at the first version insert.

### 3.2 Implementation (smallest reliable correction)

- `DocumentVersionRow` now models `version_id`, `content_snapshot`, `change_summary`.
- `mapVersionRow` reads `content_snapshot` (jsonb object **or** legacy JSON string) and `change_summary`; `versionId` now maps `version_id` (previously it incorrectly mapped `document_id`).
- `create()` and `createWithDuplicateHandling()`:
  - insert `version_id`, `content_snapshot` (object, not a pre-stringified value) and `change_summary`;
  - insert `linkage_id` on the initial linkage;
  - insert `expiry_record_id` on the expiry record.
- `createVersion()` inserts `version_id`, `content_snapshot` and `change_summary`.
- `createLinkage()` and `createExpiryRecord()` now supply their required business ids.

No redesign, new abstraction or schema migration was introduced — the live schema is already correct; only the repository was wrong.

### 3.3 Persistence evidence (verified)

Unit evidence: the document suite passes, including the new tests that assert the emitted payload contains `content_snapshot`/`change_summary` + `version_id`, contains no `content_data`/`content_change_summary`, and maps jsonb and legacy-string snapshots.

Database evidence: the exact payload shape was executed against the live dev schema inside a transaction and rolled back:

- document + linkage + `document_versions` (v1) insert: **1 persisted version** returned inside the transaction;
- expiry variant: **1 expiry row** persisted inside the transaction;
- after `ROLLBACK`: `documents = 0`, `document_versions = 0`, `document_linkages = 0`, `document_expiry_records = 0` — no residue.

This confirms the first version persists correctly without leaving test data.

---

## 4. WP-2 — PostGIS Foundation

### 4.1 Availability and permission

| Check | Result |
|---|---|
| Available extension | `postgis 3.3.7` (also raster/sfcgal/topology available, unused) |
| Installed before | none |
| Session role | `postgres` (not superuser) |
| Permission probe | `BEGIN; CREATE EXTENSION IF NOT EXISTS postgis; ROLLBACK;` succeeded; `pg_extension` unchanged after rollback |

Conclusion: PostGIS is available and the development database permits enabling it. No infrastructure or credential change was made.

### 4.2 Migration applied

- File: `web/src/infrastructure/migrations/105_i8_wp2_postgis_foundation.sql`
- Applied via Supabase migration mechanism, recorded as `20261209100401` / `i8_wp2_postgis_foundation`.
- Forward-only and idempotent (`IF NOT EXISTS` guards).

Contents (scope-minimal):
1. `CREATE EXTENSION IF NOT EXISTS postgis WITH SCHEMA extensions;`
2. Add a **stored generated** `location geometry(Point,4326)` to `logistics_schema.gps_location_updates`, computed from `longitude` (X) and `latitude` (Y), with a range guard returning `NULL` for out-of-range coordinates.
3. `CREATE INDEX idx_gps_location_gist ... USING GIST (location);`
4. Column comment documenting the derivation.

Using a generated column means existing rows are computed during the table rewrite (backfill) and every future insert stays spatially correct without changing the GPS ingestion code. `latitude`/`longitude` and all existing columns are preserved unchanged.

### 4.3 Live schema verification (read-only after apply)

| Evidence | Result |
|---|---|
| `pg_extension` | `postgis 3.3.7`, schema `extensions` |
| `information_schema.columns` | `location` is `USER-DEFINED` `extensions.geometry`, nullable, `is_generated = ALWAYS`; generation expression uses `ST_SetSRID(ST_MakePoint(longitude, latitude), 4326)` with the -90/90 and -180/180 guard |
| `pg_indexes` | `idx_gps_location_gist ... USING gist (location)` present; existing btree indexes retained |
| Spatial function check | `postgis_version() = 3.3 USE_GEOS=1 USE_PROJ=1`; `ST_AsText(ST_SetSRID(ST_MakePoint(32.5832,-25.9653),4326)) = POINT(32.5832 -25.9653)`; `ST_DWithin(...::geography, ..., 1000) = true` |
| Row counts | `gps_location_updates = 0`, all with `location` null (no data to backfill in dev) |

### 4.4 Deliberate WP-2 boundaries

Not implemented (deferred by authorization): geofence tables/polygons, region/corridor geometry, border-crossing events, offline sync, and any spatial API endpoint. The legacy `gps_telemetry` table was left untouched. These are WP-3+ work.

---

## 5. Tests Executed (exact results)

| Command | Result |
|---|---|
| `npx tsc --noEmit` (in `web/`) | **exit 0**, no diagnostics |
| `npx vitest run src/modules/mod-004-documents src/__tests__/i8-wp2-postgis-foundation.test.ts` | **4 files / 210 tests passed**, exit 0 |
| `npx vitest run` (full suite) | **150 files / 3137 tests passed**, exit 0 |
| `npx vitest run src/modules/mod-004-documents/__tests__/documents-api-route.test.ts` | **89 tests passed** (85 pre-existing + 4 WP-1) |
| `npx vitest run src/__tests__/i8-wp2-postgis-foundation.test.ts` | **6 tests passed** |

The WP-2 suite is a static migration-contract test (it reads the migration file and asserts PostGIS enablement, Point/4326, longitude-as-X/latitude-as-Y ordering, range guards, GiST index, and absence of later-package objects). It is explicitly **not** a live-database integration test; live spatial behaviour is evidenced in §4.3 by direct database inspection and query execution.

---

## 6. Database Verification: Read-Only vs Mutation

**Mutations performed (authorized, development only):**
- One forward-only migration applied: PostGIS extension, generated `location` column, GiST index, column comment.
- Transactional verification inserts for WP-1 and the PostGIS shape; **all rolled back**.

**Read-only checks performed:**
- Extension availability/installation, role privileges, column definitions, generation expression, indexes, spatial function output, and row counts.
- Post-rollback counts confirm no verification data persists.

No production access, credential change, infrastructure change or non-dev mutation occurred.

---

## 7. Unresolved Limitations / Blockers

1. **No blockers.** PostGIS enabled successfully; both work packages completed.
2. WP-2 does not add region/corridor geometry or geofence polygons — required later by WP-3 and intentionally out of scope now.
3. The repository has no live-database integration-test harness; WP-2 migration coverage is static. Live verification was performed manually via MCP and is recorded in §4.3.
4. The legacy `gps_telemetry` table remains unused/deny-all; consolidating or retiring it is a later data-hygiene task.
5. The `location` column is `NULL` for invalid coordinates by design; the application already rejects out-of-range values, so this is defence in depth, not a new failure mode.
6. `mapVersionRow` accepts both jsonb objects and legacy JSON strings for backward compatibility; this is intentional and covered by test.

---

## 8. Final Git State

- HEAD unchanged: `352e709a1c74c147c4ba8e3eb97eff88d70e6568`
- Working-tree entries: **87** (83 pre-existing + 2 intended modifications + 2 new files).
- Intended changes only:
  - `M web/src/modules/mod-004-documents/infrastructure/repositories/document-repository.ts`
  - `M web/src/modules/mod-004-documents/__tests__/documents-api-route.test.ts`
  - `?? web/src/infrastructure/migrations/105_i8_wp2_postgis_foundation.sql`
  - `?? web/src/__tests__/i8-wp2-postgis-foundation.test.ts`
- All other pre-existing modified/untracked files are preserved unchanged. No commit, push, branch change or deployment was performed.

---

## 9. Conclusion

- **WP-1: complete and verified.** Document creation and version persistence now match the live schema, including required business ids; no residual data.
- **WP-2: complete and verified.** PostGIS 3.3.7 is enabled, a range-guarded derived Point column and GiST index exist on GPS updates, and spatial queries execute correctly.

**Stopped after WP-2 as directed. WP-3 and all other I-8 work remain unauthorized pending further LA approval.**

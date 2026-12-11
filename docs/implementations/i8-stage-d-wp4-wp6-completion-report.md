# I-8 Stage D — WP-4 (Offline Tracking/Sync) and WP-6 (Logistics Operations/Shipments) Completion Report

**Status:** WP-4 and WP-6 implemented and verified in the development environment.
**Not claimed:** I-8 completion. WP-7, WP-8 and WP-9 were not implemented. WP-9 independent final verification remains outstanding.
**Development only:** no production, provider, credential or infrastructure changes were made. No commit, push, deployment, reset, stash, clean, revert or branch operation was performed.

---

## 1. Starting git state and preservation

| Item | Value |
|---|---|
| Repository | `G:\NexCargo\nexcargov2` |
| Branch | `main` |
| HEAD (start and end) | `352e709a1c74c147c4ba8e3eb97eff88d70e6568` |
| Working tree at start | 99 entries: 75 modified + 24 untracked, 0 deletions |
| Working tree at end | 118 entries: 83 modified + 35 untracked, 0 deletions |

The start state matched the accepted baseline exactly. The 18-entry increase is the WP-4/WP-6 change set: 8 previously clean files modified, 10 new files/directories. Two baseline-modified files (`gps-ingestion-service.ts`, `gps-update-repository.ts`) were extended in place and therefore did not add entries.

All accepted WP-1/WP-2/WP-3/WP-5 work and all unrelated modified/untracked files remain present. No historical report was overwritten. The only existing test file changed was `src/__tests__/i5-operations.test.tsx`, to add a stub for the new shipment read now used by the Transporter operations page; its assertions were not weakened.

---

## 2. Governing requirements and scope

### WP-4 — offline tracking/sync

Implemented against MOD-008 §§4.4, 5.2, 5.3 and MOD-003 §§4.5, 7.4:

- Events are queued locally during connectivity loss and replayed in capture order.
- The client capture time is preserved separately from the server receipt time.
- Offline replay is idempotent by a device-generated event identity.
- Driver identity, active assignment and Transporter ownership are enforced before and at persistence.
- Invalid coordinates, malformed items, unauthorized callers and stale items are rejected safely.
- Per-item results distinguish `ACCEPTED`, `DUPLICATE`, `REJECTED` and `RETRYABLE`.
- Online GPS ingestion through `/api/tracking/[trackingId]/gps` is unchanged in behaviour.
- No second GPS pipeline, duplicate tracking state, worker fleet, broker or scheduler was added.

### WP-6 — logistics operations/shipments

Implemented against MOD-014, MOD-003 and the existing booking/contract/fleet/tracking model:

- One canonical `logistics_schema.shipments` record per confirmed booking/contract and its authoritative tracking record.
- MOD-003's tracking state machine remains the sole lifecycle authority; shipment status is materialised from it.
- Party visibility and Transporter ownership are enforced by database RLS and by the API session.
- The Transporter operations UI reads persisted shipment data.
- No recurring contracts, negotiation/amendments, border/corridor processing, geofence administration, generic workflow framework or financial privilege exposure was added.

---

## 3. WP-4 implementation

### 3.1 Migration 108 — `108_i8_wp4_offline_tracking_sync.sql`

- Added `gps_location_updates.client_event_id uuid` (nullable for online samples).
- Added partial unique index `uq_gps_location_updates_tracking_client_event` on `(tracking_id, client_event_id) WHERE client_event_id IS NOT NULL`.
- Added ordered read index `(tracking_id, timestamp asc)`.
- Added database range checks for latitude, longitude, speed, accuracy, heading and battery.
- Documented the MOD-003 source vocabulary `GPS / NETWORK / OFFLINE_SYNC`.
- `timestamp` remains the client event time; `created_at` remains the server receipt time. No existing value is rewritten.

### 3.2 Migration 110 — `110_i8_wp4_gps_transporter_ownership.sql`

- Added `SECURITY DEFINER` predicate `logistics_schema.driver_owns_tracking(uuid)`.
- The predicate derives the Driver from `auth.uid()`, joins `drivers → fleets → shipment_tracking_records → bookings`, and requires `fleets.ownerid = bookings.transporter_id`.
- Added a **RESTRICTIVE** INSERT policy `"Driver GPS transporter ownership"` on `gps_location_updates` for `authenticated`, without weakening the existing assignment-scoped permissive policy from migration 070.

### 3.3 Repository/service changes

`gps-update-repository.ts`:

- `CreateGpsUpdateParams` now accepts optional `timestamp` and `clientEventId`.
- `create()` writes `client_event_id`, preserves an explicit event time, and converts a `23505` unique violation on the idempotency boundary into `DuplicateGpsEventError`.
- Added `getByClientEventId()` and `getLatestTimestamp()`.

`gps-ingestion-service.ts`:

- Added `ingestOffline(params, { evaluateGeofences })`.
- It reuses the same append-only repository and the same `evaluate_geofences` RPC; it sets `source='OFFLINE_SYNC'` and `is_offline=true`.

`offline-sync-service.ts` (new):

- Validates shape, UUIDs, coordinates, telemetry ranges and time window (30 days, 5-minute future skew).
- Sorts deterministically by capture time, then `clientEventId`.
- Resolves `resolveDriverAssignment()` and `driver_owns_tracking()` once per tracking record per batch.
- Applies items oldest-first.
- An item older than the latest persisted position is stored but evaluated with `evaluateGeofences=false`, so geofence state does not regress.
- Classifies write outcomes as `ACCEPTED`, `DUPLICATE`, `REJECTED` or `RETRYABLE` with actionable codes.

`/api/mobile/sync/route.ts` (replaced scaffold):

- Requires authentication via `assertApiAuth`.
- Accepts `{ items: [...] }` (also `{ events: [...] }`).
- Enforces a maximum batch of 500.
- Returns per-item results plus accepted/duplicate/rejected/retryable counts.
- Preserves 401/403 denial mapping.

### 3.4 Durable client outbox

`mod-008-mobile/domain/services/offline-outbox.ts` (new, exported from the module barrel):

- Framework-agnostic `OfflineOutbox` with a minimal `Storage` adapter; defaults to `localStorage` when available and an in-memory fallback otherwise.
- Idempotent `enqueue()` by `clientEventId`.
- Deterministic `pending()` ordering by capture time, sequence number and event id.
- `flush(send)` applies server verdicts: accepted/duplicate → `SYNCED`; rejected → `REJECTED`; retryable → `PENDING`, bounded by `maxRetries` then `CONFLICT_DETECTED`.
- Retention bound: 30 days for terminal events and a 500-item default cap, with terminal history removed before unsent events.

---

## 4. WP-4 evidence

### 4.1 Static/migration evidence

Focused tests pin:

- `client_event_id` and the partial unique idempotency index;
- event-time ordering index;
- all six telemetry range checks;
- `driver_owns_tracking`, the restrictive policy and the `authenticated` grant;
- absence of `CREATE TABLE`, `pg_cron`, broker or worker constructs.

### 4.2 Mocked unit/service evidence

The service tests prove:

- out-of-order input is persisted oldest-first;
- an older sample is accepted without geofence regression;
- a duplicate replay is reported `DUPLICATE` and not written again;
- no active assignment produces `REJECTED / NO_ACTIVE_ASSIGNMENT` and no write;
- a Driver whose fleet owner differs from the booking Transporter produces `REJECTED / TRANSPORTER_MISMATCH` and no write;
- an unavailable ownership predicate produces `RETRYABLE`;
- the outbox deduplicates, applies server verdicts, retains only retryable items and bounds its size.

### 4.3 Transactional live-database evidence

Applied to live development database `cvdggspiudmudbbdkjrc` as migrations:

| Applied name | Recorded at |
|---|---|
| `i8_wp4_offline_tracking_sync` | 2026-12-09 13:19:04 |
| `i8_wp6_logistics_shipments` | 2026-12-09 13:19:51 |
| `i8_wp4_gps_transporter_ownership` | 2026-12-09 13:21:16 |

Verified live:

- `client_event_id` column, partial unique index and timestamp index exist.
- All six range constraints exist.
- `driver_owns_tracking` is `SECURITY DEFINER`, executable by `authenticated`, and the restrictive INSERT policy is `RESTRICTIVE`.
- A transactional test inserted one offline sample, confirmed a duplicate `client_event_id` raised `unique_violation`, and confirmed latitude `91` raised `check_violation`; the transaction was rolled back and the table returned to 0 rows.

### 4.4 Real API execution

A production server was started locally (`next start`, ports 3123/3124) and the new endpoints were called without a session:

| Request | Result |
|---|---|
| `GET /api/logistics` | HTTP 401 `{"error":"unauthorized","message":"Authentication required"}` |
| `POST /api/mobile/sync` with a valid body shape | HTTP 401 `{"error":"unauthorized","message":"Authentication required"}` |
| `GET /api/logistics/[id]` | HTTP 401 `{"error":"unauthorized","message":"Authentication required"}` |

This proves the real routes load and fail closed without authentication. Authenticated HTTP execution was not performed because no test session/credential was introduced.

---

## 5. WP-6 implementation

### 5.1 Migration 109 — `109_i8_wp6_logistics_shipments.sql`

The previously unused `logistics_schema.shipments` table (0 rows, RLS enabled, no policies, no grants) was verified as non-authoritative before use.

Added:

- `booking_id`, `shipment_tracking_id`, `shipper_id`, `transporter_id`, `completed_at`.
- Foreign keys to `bookings`, `shipment_tracking_records` and `contracts`.
- Partial unique indexes:
  - one shipment per booking;
  - one shipment per contract;
  - one shipment per tracking record.
- Status check covering `CREATED` through `COMPLETED` plus `CANCELLED`.
- `trg_shipment_from_tracking` (AFTER INSERT on `shipment_tracking_records`): creates the canonical shipment with booking/contract/tracking/party links, route text and estimated arrival. Uses `ON CONFLICT ... DO NOTHING` on the tracking link.
- `trg_shipment_sync_status` (AFTER UPDATE OF status): mirrors the tracking state machine into the shipment, sets `actual_arrival` on `DELIVERED`/`COMPLETED`, and `completed_at` on `COMPLETED`.
- Backfill of existing confirmed tracking records.
- RLS SELECT policies for shipper, Transporter, governance roles and delegated operational readers.
- `SELECT` grant to `authenticated`; full DML grant to `service_role` only. Writes remain trigger/system-owned.

### 5.2 Repository/service/API

`shipment-repository.ts` (new):

- Session-scoped reads: `list`, `getById`, `getByTrackingId`, `getByBookingId`.
- No writes and no service-role client.

`logistics-operations-service.ts` (new):

- Thin list/get boundary plus an explicit `getShipmentForTransporter(id, transporterId)` ownership assertion for the UI.

`/api/logistics/route.ts` (replaced scaffold):

- Authenticated `GET` list with optional `status`, `bookingId`, `limit`, `offset`.
- RLS decides row visibility.

`/api/logistics/[id]/route.ts` (new):

- Authenticated detail read; nonexistent and foreign shipments both return 404.

### 5.3 Transporter UI

- `transporter/operations/page.tsx` now reads persisted shipments for the session Transporter and shows a shipment record id/status column.
- `transporter/operations/[id]/page.tsx` now loads the shipment by tracking id and shows its canonical id and status in the shipment card.
- New translation keys `col_shipment_record` and `shipment_record_missing` in `en` and `pt`.

---

## 6. WP-6 lifecycle evidence

### 6.1 Authoritative lifecycle

The authoritative source is unchanged: `shipment_tracking_records.status`, driven by the MOD-003 tracking state machine and its existing SECURITY DEFINER status RPC. A shipment is a canonical logistics projection, not a second state machine.

Verification:

- Existing confirmed tracking record `ce28e62d-ded6-4dcf-8e3c-ba9febb0e4e7` was backfilled into shipment `493e6b1c-d76b-4cc5-8051-810d8ed43185`.
- The row links booking `827194cf-185f-4ef3-b59b-61d5284bad46`, contract `a38816b7-7561-4319-bcbb-976edcafeb24`, shipper `666ed3aa-...`, transporter `e0fe13fd-...`, and status `DELIVERED`.

### 6.2 Transactional trigger test

Within a rolled-back transaction:

1. Inserted a temporary tracking record for the other confirmed booking.
2. Confirmed exactly one shipment was created with the correct booking, contract, shipper and Transporter.
3. Updated the tracking status to `COMPLETED`.
4. Confirmed the shipment status mirrored to `COMPLETED` and `completed_at` was set.
5. Rolled back; post-rollback shipment count remained 1 and the temporary tracking record was absent.

### 6.3 Live RLS verification

Using `SET LOCAL ROLE authenticated` with `request.jwt.claims` in rolled-back transactions:

| Caller | Visible shipment rows |
|---|---|
| Booking Transporter `e0fe13fd-...` | 1 |
| Booking shipper `666ed3aa-...` | 1 |
| Unrelated user `99999999-...` | 0 |
| Another confirmed booking's Transporter `22222222-...` (no tracking record yet) | 0 |

This confirms party visibility and Transporter ownership at the database boundary.

---

## 7. Exact files and migrations

### New files

- `web/src/infrastructure/migrations/108_i8_wp4_offline_tracking_sync.sql`
- `web/src/infrastructure/migrations/109_i8_wp6_logistics_shipments.sql`
- `web/src/infrastructure/migrations/110_i8_wp4_gps_transporter_ownership.sql`
- `web/src/modules/mod-003-tracking/application/services/offline-sync-service.ts`
- `web/src/modules/mod-003-tracking/application/services/logistics-operations-service.ts`
- `web/src/modules/mod-003-tracking/infrastructure/repositories/shipment-repository.ts`
- `web/src/modules/mod-008-mobile/domain/services/offline-outbox.ts`
- `web/src/app/api/logistics/[id]/route.ts`
- `web/src/__tests__/i8-wp4-offline-sync.test.ts`
- `web/src/__tests__/i8-wp6-logistics-shipments.test.ts`

### Modified files

- `web/src/modules/mod-003-tracking/infrastructure/repositories/gps-update-repository.ts`
- `web/src/modules/mod-003-tracking/application/services/gps-ingestion-service.ts`
- `web/src/modules/mod-008-mobile/index.ts`
- `web/src/app/api/mobile/sync/route.ts`
- `web/src/app/api/logistics/route.ts`
- `web/src/app/[locale]/(transporter)/transporter/operations/page.tsx`
- `web/src/app/[locale]/(transporter)/transporter/operations/[id]/page.tsx`
- `web/locales/en/common.json`
- `web/locales/pt/common.json`
- `web/src/__tests__/i5-operations.test.tsx` (adds a shipment repository stub only)

---

## 8. Database schema, RLS and authorization

### WP-4

- Identity: Supabase session; Driver must be linked by `drivers.platform_user_id = auth.uid()`.
- Assignment: a `PLANNED`/`ACTIVE` `asset_assignments` row for the specific tracking record (existing migration 070 policy plus `resolveDriverAssignment`).
- Transporter ownership: driver's `fleets.ownerid` must equal the booking's `transporter_id` (new predicate plus restrictive policy).
- Idempotency: `(tracking_id, client_event_id)` unique index.
- Range enforcement: database check constraints, in addition to application validation.
- Writes remain append-only through the existing GPS table and geofence RPC.
- No RLS weakening and no assignment bypass.

### WP-6

- `shipments` has RLS enabled and four SELECT policies:
  - shipper sees own;
  - Transporter sees own;
  - governance (`MODERATOR`/`ADMIN`/`SUPER_ADMIN`) sees all;
  - delegated operational reader sees the delegated Transporter's rows.
- `authenticated` has `SELECT` only; `service_role` has DML. Authenticated clients cannot insert or mutate shipments directly.
- Shipment creation and status mirroring run in `SECURITY DEFINER` triggers from the authoritative tracking record.
- One-to-one uniqueness prevents duplicate booking, contract or tracking shipments.
- No financial or governance privilege is exposed through the logistics API.

---

## 9. Tests and results

All commands were run from `web/`.

| Command | Result | Exit |
|---|---|---|
| `npx vitest run src/__tests__/i8-wp4-offline-sync.test.ts src/__tests__/i8-wp6-logistics-shipments.test.ts` | 2 files, 21 tests passed | 0 |
| `npx vitest run src/modules/mod-002-booking src/modules/mod-003-tracking src/modules/mod-014-fleet-assets src/__tests__/i5-fleet-write-routes.test.ts src/__tests__/i6-contract-completion-migration.test.ts src/__tests__/fi503-contract-disclosure.test.ts` | 31 files, 501 tests passed | 0 |
| `npx vitest run src/__tests__/i5-operations.test.tsx` | 1 file, 78 tests passed | 0 |
| `npx vitest run` | 154 files, 3187 tests passed | 0 |
| `npx tsc --noEmit` | no errors | 0 |
| `npm run build` | production build completed | 0 |
| `npx eslint <14 changed TS/TSX files>` | no findings | 0 |

### Evidence classes

- **Static:** migration-contract tests that read the forward-only SQL.
- **Mocked unit/service:** validation, ordering, classification, outbox, UI-adjacent service.
- **Transactional live DB:** schema application, trigger materialisation/status mirroring, duplicate and range blocking, all rolled back.
- **Live DB RLS:** role/claims-scoped read counts.
- **Real API execution:** unauthenticated HTTP 401 evidence from `next start`.
- **Not performed:** authenticated end-to-end HTTP sync with a real mobile session, and independent WP-9 verification.

Changed-file lint note: `npx eslint src/__tests__/i5-operations.test.tsx` reports four pre-existing `@typescript-eslint/no-explicit-any` errors (lines 59, 65, 78, 924). The small shipment-repository stub added for WP-6 introduces none, and the 14 WP-4/WP-6 implementation and test files lint clean.

---

## 10. Limitations, dependencies and recommendations

### Limitations and dependencies

- There is no implemented native mobile client in the repository; `OfflineOutbox` is a framework-agnostic client library, not a device integration.
- Authenticated success-path HTTP execution was not run; the service and route are covered by mocked unit tests, and the DB write boundary by live schema/policy inspection.
- The development Driver row currently has `platform_user_id = NULL`, so a real Driver session could not be exercised against the live database.
- Shipment status is a projection. Any future ingestion or status path must continue to go through `shipment_tracking_records`; direct shipment status writes are intentionally not granted to `authenticated`.
- Existing legacy shipment columns (`listing_id`, `driver_id`, `vehicle_id`, `border_crossing`, `corridor_id`) remain untouched and unused by this work.
- The 30-day/500-item limits and 5-minute future skew are implementation choices, not specification constants.
- Backfill covers tracking records that existed at migration time; the trigger covers all later records, including the admin recovery route `/api/tracking/init`.

### WP-4 recommendations

1. Add an authenticated end-to-end sync test with a seeded Driver account, fleet, assignment and booking.
2. Wire `OfflineOutbox` into the real mobile client when one exists, with an encrypted persistent storage adapter.
3. Consider a database-side stale guard if a second GPS ingestion path is ever introduced; today the only offline path is this service.
4. Add operational telemetry for `RETRYABLE` codes and conflict age.
5. Keep the retention/batch limits configurable per device class.

### WP-6 recommendations

1. Add dedicated RLS tests for the delegated operational reader path.
2. Monitor bookings confirmed before migration 109 for missing shipment projection (currently one confirmed booking has no tracking record, so it correctly has no shipment).
3. Keep the logistics API read-only until a state transition needs a shipment-specific surface; route such transitions through the tracking state machine.
4. Add a shipment reference to related documents and notifications only if a governed requirement appears.
5. Include WP-4/WP-6 in the WP-9 independent verification; this report does not claim I-8 completion.

---

## Final git status

- HEAD: `352e709a1c74c147c4ba8e3eb97eff88d70e6568` (unchanged)
- Branch: `main`
- Working tree: 118 entries (83 modified + 35 untracked), 0 deletions
- No commit, push, deployment, reset, stash, clean, revert or branch operation was performed.

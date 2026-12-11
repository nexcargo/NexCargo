# I-8 OVP-1 — Operational Validation Report (WP-1 through WP-8)

**Date:** 2026-12-10  
**Repository:** `G:\NexCargo\nexcargov2`  
**Branch:** `main`  
**Baseline Commit:** `352e709a1c74c147c4ba8e3eb97eff88d70e6568`  
**Development Supabase Project:** `cvdggspiudmudbbdkjrc`  
**Mode:** Validation-only + LA-authorized targeted fix (`114_i8_ovp1_public_driver_owns_tracking.sql`)

---

## 1. Executive Summary & Recommendation

**Recommendation: CONDITIONAL ACCEPTANCE (All non-governance operational paths verified)**

All testable operational paths across **WP-1 through WP-8** (Areas 1, 2, 3a, 4, 5, 6, 7, and 8) now pass genuine authenticated end-to-end HTTP/API + live DB persistence checks:
- The **Area 1 (Offline Sync)** `404 PGRST202` defect (`public.driver_owns_tracking` missing) was resolved under LA authorization via [114_i8_ovp1_public_driver_owns_tracking.sql](file:///G:/NexCargo/nexcargov2/web/src/infrastructure/migrations/114_i8_ovp1_public_driver_owns_tracking.sql) (`SECURITY INVOKER`, `authenticated`-only), applied to `cvdggspiudmudbbdkjrc` via `psql`. Re-testing `POST /api/mobile/sync` confirmed `ACCEPTED`, `DUPLICATE_EVENT`, `DUPLICATE_IN_BATCH`, out-of-order acceptance, and `NO_ACTIVE_ASSIGNMENT` rejection.
- **Governance-only actions** (e.g., `POST /api/logistics/[id]/compliance`) remain **BLOCKED** because no GoTrue-ready `MODERATOR`/`ADMIN`/`SUPER_ADMIN` identity exists in dev (`11111111…` and `33333333…` have `NULL` `instance_id`).

---

## 2. Authenticated Identities Used (No Secrets)

| Label | User ID | Email | Effective Role |
|---|---|---|---|
| `shipper` | `666ed3aa-204a-45ad-83f5-b9cf0d4d8df8` | `geral@adilsonconst.co.mz` | `SHIPPER` |
| `transporter` | `e0fe13fd-6606-475f-a945-0a35ad879f27` | `graciofilimao@gmail.com` | `TRANSPORTER` |
| `unrelated` | `84a253d4-…` | `fc.moderator.…` | None |
| `driver` | `5691c885-…` | `fc.driver.…` | None (linked to temporary isolated driver `662fdca3-6d83-4dd5-be31-c8df7fd2cbf2`) |

---

## 3. Area-by-Area Validation Results

### Area 1 — Offline Sync (`POST /api/mobile/sync`) — **PASS (After Migration 114)**
- **Anonymous:** `401 Unauthorized`
- **Shipper:** Denied (`NO_ACTIVE_ASSIGNMENT`)
- **Initial run (pre-fix):** Valid driver item returned `RETRYABLE` (`OWNERSHIP_CHECK_UNAVAILABLE`) due to `404 PGRST202` (`public.driver_owns_tracking` missing).
- **Post-fix (`114_i8_ovp1_public_driver_owns_tracking.sql` applied via `psql`):**
  - **Valid driver item:** `accepted: 1, retryable: 0` (`status: "ACCEPTED"`)
  - **Replay of same `clientEventId`:** `duplicate: 1` (`status: "DUPLICATE", code: "DUPLICATE_EVENT"`)
  - **In-batch duplicate:** `accepted: 1, duplicate: 1` (`code: "DUPLICATE_IN_BATCH"`)
  - **Out-of-order item:** `accepted: 1`
  - **Foreign tracking (`7bd88d8e…`):** `rejected: 1` (`NO_ACTIVE_ASSIGNMENT`)

### Area 2 — Shipment List & Detail (`GET /api/logistics`, `GET /api/logistics/[id]`) — **PASS**
- Anonymous `GET /api/logistics` → `401`
- `shipper` & `transporter` → `200` (returns `493e6b1c-d76b-4cc5-8051-810d8ed43185`)
- `unrelated` & `driver` → `200` (`shipments: []`)
- Detail `493e6b1c…`: `shipper` `200`, `transporter` `200`, `unrelated` `404`
- Foreign `e97dded7…` and non-existent `00000000…`: `404` for both `shipper` and `unrelated` (non-leakage confirmed).

### Area 3 — Corridors, Compliance & Border Events — **PARTIAL PASS / BLOCKED**
- **3a Corridors & Compliance:**
  - `GET /api/logistics/corridors`: anonymous `401`, `shipper` `200` (3 active corridors: `BEIRA`, `MAPUTO`, `NACALA`)
  - `POST /api/logistics/493e6b1c…/corridor` (`shipper`, `BEIRA`): `200` (`USER_CONFIRMED`)
  - `GET /api/logistics/493e6b1c…/compliance` (`shipper`): `200` (`[]`)
  - `POST /api/logistics/493e6b1c…/compliance` (`shipper`): `403` (`Role 'SHIPPER' is not authorized to access resource 'compliance_record'`). Governance happy path **BLOCKED** (no GoTrue governance session).
- **3b Border Event `PATCH /api/logistics/border-events/669c94c3-4c36-492b-aeaf-41665921d2a5`:**
  - Anonymous `401`, `shipper` `403`, `driver` `403` (`No effective role resolved`), `transporter` invalid status `400 INVALID_VALIDATION_STATUS`, `transporter` valid status `404 BORDER_EVENT_NOT_FOUND`.

### Area 4 — Contract Amendments (`POST /api/contracts/[id]/amendments`, `PATCH /api/contracts/amendments/[amendmentId]`) — **PASS**
- `shipper` proposes `PRICE_ADJUSTMENT` on `a38816b7…` → `201` (`AMD-d5fe29137d634eb0b78ff6174ec9e158`, `PENDING`)
- `shipper` attempts self-approval → `403` (`the counterparty must decide the amendment`)
- `transporter` approves → `200` (`APPROVED`, `contractVersion: 2`)

### Area 5 — Recurring Contracts (`POST /api/contracts/[id]/recurring`, `POST /api/recurring/[id]/generate`) — **PASS**
- `shipper` creates `MONTHLY` recurring contract on `a38816b7…` → `201` (`06ed9e21-75ee-4aac-a45a-a200ce0c6bbe`)
- `shipper` generates `2026-12` → `201` (`childListingId: cbd08836-63df-4211-a157-f232abeec9e0`)
- `shipper` repeats `2026-12` → `409 PERIOD_ALREADY_GENERATED` (idempotency confirmed)

### Area 6 — Negotiations (`POST /api/negotiations`, `/offers`, `/decide`) — **PASS**
- `shipper` opens/reuses thread `4f7721ef-76af-4588-a142-88e25da76188` on listing `f90bc869…` with transporter `e0fe13fd…`
- `shipper` submits offer (`price: 15000`, `MZN`) → `201` (`75e6b495-efe0-4af1-8314-984a3bbaa953`)
- `shipper` attempts to decide own offer → `403` (`the offeror cannot decide its own offer`)
- `transporter` accepts → `200` (`ACCEPTED`)

### Area 7 — Document Upload (`POST /api/documents/upload`) — **PASS (Fail-Closed)**
- Anonymous → `401`
- `shipper` uploads `ovp1-test.pdf` (`linkedEntityType: 'booking'`) → `201` with `status: 'UPLOADED'` (fail-closed scan-gate: does not auto-verify without malware scanner).

### Area 8 — Direct GPS Ingestion & Geofencing (`POST /api/tracking/[trackingId]/gps`) — **PASS**
- Anonymous `401`, `shipper` `403`, `driver` foreign tracking `403`, `driver` invalid coords `400`
- `driver` valid point inside Beira geofence (`-19.8436, 34.8389`) → `200 { success: true }`, persisted to `gps_location_updates`, triggered `evaluate_geofences`, created `border_crossing_events` row, and emitted `BORDER_CHECKPOINT_REACHED` tracking event.

---

## 4. Regression & TypeScript Verification

- **`npx tsc --noEmit`:** Exit `0` (0 errors)
- **Focused Vitest (`i8-wp4-offline-sync.test.ts`, `i8-wp7-wp8-stage-e.test.ts`):** **2 files / 35 tests passed**

---

## 5. Residual State & Cleanup

- `logistics_schema.shipments` (`493e6b1c…`) `corridor_id` was restored to `NULL`.
- `service_role` is denied `DELETE`/`UPDATE` on `logistics_schema` and `marketplace_schema` tables, and `supabase-postgres` MCP is read-only. Therefore, the temporary OVP-1 test rows (isolated driver `662fdca3…`, `asset_assignments`, `geofences`, `gps_location_updates`, `border_crossing_events`, today's `tracking_events`, `contract_amendments`, `recurring_contracts`, `recurring_contract_generations`, child listing `cbd08836…`, `documents`, and `contracts` `a38816b7…` `version = 2`) remain in the dev DB until deleted by a `postgres`/owner SQL session.

---

## 6. External Dependencies

- Governance user GoTrue `instance_id` provisioning (dev)
- Malware scanning provider (WP-1/WP-3)
- Native mobile outbox client (WP-4)
- Real external GPS device ingestion (WP-3/WP-4)

# I-8 OVP-2 — Development Database Reconciliation & Final Acceptance Report

**Date:** 2026-12-11  
**Repository:** `G:\NexCargo\nexcargov2`  
**Branch:** `main`  
**Baseline HEAD:** `352e709a1c74c147c4ba8e3eb97eff88d70e6568` (unchanged)  
**Development Supabase Project:** `cvdggspiudmudbbdkjrc`  
**Mode:** Reconciliation and verification only. No feature development, no commit, no push, no deployment, no production access.

---

## 1. Executive Recommendation and I-8 Status

**Recommendation: CONDITIONAL CLOSURE of I-8.**

- **Implementation acceptance:** CONFIRMED for WP-1 through WP-8. Migration 114 is correct, independently reviewed, and genuinely fixes the OVP-1 `PGRST202` runtime defect.
- **Operational workflow validation:** CONFIRMED for the principal authenticated paths (offline sync, GPS/geofence, shipments, corridors, amendments, recurring contracts, negotiations, document upload fail-closed behaviour). Governance-only compliance recording remains **BLOCKED** and is not claimed as passed.
- **Development database hygiene:** RESTORED. All OVP-1/OVP-2 test data was removed through an authorized `postgres` owner session inside a single asserted transaction; pre-existing fixtures were preserved.
- **External dependency readiness:** NOT MET. No malware scanner, no native mobile outbox client, no real external GPS-device ingestion, and no usable governance identity exist in the development environment.
- **Production readiness (I-14):** NOT ASSESSED / NOT MET by definition; this report makes no production claim.

Closure is conditional on the carry-forward items in §11 (governance identity provisioning decision, scanning provider, native outbox, external GPS integration, and recording migration 114 in migration history).

---

## 2. Git and Migration Baseline

### 2.1 Git

| Item | Value |
|---|---|
| Branch | `main` |
| HEAD | `352e709a1c74c147c4ba8e3eb97eff88d70e6568` |
| Staged changes | 0 |
| Modified tracked files | 84 |
| Untracked files/directories | 57 |
| Deleted files | 0 |
| Total working-tree entries | 141 |

The 141 entries match the post-OVP-1 baseline (OVP-1 added two untracked artifacts: its report and migration 114). No staging, commit, push, deploy, reset, clean, stash, revert, checkout or branch operation was performed.

Note: `next dev` automatically rewrote the Next.js agent block in `web/AGENTS.md` during verification. The original block was manually restored; `git diff -- web/AGENTS.md` is empty and the modified-file count returned to 84.

### 2.2 Migration files and live history

Migration files `105`–`114` exist in `web/src/infrastructure/migrations/`. `supabase_migrations.schema_migrations` contains 103 rows. Migrations 105–113 are recorded under timestamp versions; **114 has no migration-history row**.

| File | Live history entry |
|---|---|
| `105_i8_wp2_postgis_foundation.sql` | `20261209100401 i8_wp2_postgis_foundation` |
| `106_i8_wp3_geofencing.sql` | `20261209111506 i8_wp3_geofencing` |
| `107_i8_wp5_document_safety.sql` | `20261209111543 i8_wp5_document_safety` |
| `108_i8_wp4_offline_tracking_sync.sql` | `20261209131904 i8_wp4_offline_tracking_sync` |
| `109_i8_wp6_logistics_shipments.sql` | `20261209131951 i8_wp6_logistics_shipments` |
| `110_i8_wp4_gps_transporter_ownership.sql` | `20261209132116 i8_wp4_gps_transporter_ownership` |
| `111_i8_wp7_border_corridor_runtime.sql` | `20261209135916 i8_wp7_border_corridor_runtime` |
| `112_i8_wp8_shipment_management.sql` | `20261209135918 i8_wp8_shipment_management` |
| `113_i8_stage_e_function_privilege_containment.sql` | `20261210082501 i8_stage_e_function_privilege_containment` |
| `114_i8_ovp1_public_driver_owns_tracking.sql` | **ABSENT** (applied via `psql`, not recorded) |

The absence of a 114 history row is a hygiene discrepancy, not a functional defect. It is reported in §11 for LA direction; no history row was inserted because doing so was not part of the authorized cleanup.

---

## 3. Migration 114 Independent Review

Source: `web/src/infrastructure/migrations/114_i8_ovp1_public_driver_owns_tracking.sql` (unmodified).

### 3.1 Signature, body and security

Live definition matches the file:

```sql
CREATE OR REPLACE FUNCTION public.driver_owns_tracking(p_tracking_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, logistics_schema, pg_temp
AS $$ SELECT logistics_schema.driver_owns_tracking(p_tracking_id); $$;
```

| Check | Result |
|---|---|
| Schema/signature | `public.driver_owns_tracking(uuid) → boolean` — correct |
| Function body | Delegates to `logistics_schema.driver_owns_tracking(uuid)` — correct |
| `SECURITY INVOKER` | Confirmed (`prosecdef = false`); inner predicate remains `SECURITY DEFINER`, owner `postgres` |
| Search path | Pinned (`public, logistics_schema, pg_temp`) |
| Owner | `postgres` |
| `authenticated` EXECUTE | Granted |
| `anon` EXECUTE | **Not granted** |
| `PUBLIC` EXECUTE | **Revoked** |
| Wrapper ACL | `{postgres=X/postgres, authenticated=X/postgres, service_role=X/postgres}` |

### 3.2 Compatibility with `OfflineSyncService`

`OfflineSyncService.resolveTransporterOwnership()` calls `supabase.rpc('driver_owns_tracking', …)` through PostgREST, which resolves `public`. Before 114 the call returned `404 PGRST202`, producing `RETRYABLE / OWNERSHIP_CHECK_UNAVAILABLE` for every genuine Driver. With 114 the RPC resolves and returns the predicate result.

### 3.3 Live regression behaviour (genuine authenticated HTTP RPC)

`POST /rest/v1/rpc/driver_owns_tracking` on the development project:

| Caller | Tracking | Status | Result | Interpretation |
|---|---|---|---|---|
| Assigned Driver `5691c885…` (temporary linked driver) | `ce28e62d…` | 200 | `true` | Assigned driver accepted |
| Same Driver | foreign `7bd88d8e…` | 200 | `false` | No assignment on foreign record |
| Shipper `666ed3aa…` | `ce28e62d…` | 200 | `false` | Not a driver |
| Transporter `e0fe13fd…` | `ce28e62d…` | 200 | `false` | Not a driver |
| Unrelated `84a253d4…` | `ce28e62d…` | 200 | `false` | Not a driver |
| Anonymous | `ce28e62d…` | 401 | `42501 permission denied` | Fail-closed |
| `service_role` | `ce28e62d…` | 403 | `42501 permission denied` | Fail-closed (inner function not granted to `service_role`) |

DB-owner inspection (`has_function_privilege`): `authenticated = true`, `anon = false`, `service_role = true` on the **wrapper only**; the inner `logistics_schema` function grants `authenticated` and `postgres` only. Consequently `service_role` cannot execute the wrapper end-to-end. This is safe (fail-closed) and not used by the application, but is noted as an observation, not a defect.

**Conclusion: migration 114 passes independent review. No correction required.**

---

## 4. OVP-1 Cleanup Manifest (Provenance and Dependencies)

All candidates were created on 2026-12-10/11 (OVP-1/OVP-2) except the pre-existing fixtures listed in §7. Pre-OVP-1 baseline for every affected table was zero except `drivers`, `asset_assignments`, `tracking_events` and `logistics_corridors`.

| # | Object | Exact ID(s) | Provenance | Dependencies | Disposition |
|---|---|---|---|---|---|
| 1 | `logistics_schema.gps_location_updates` | 10 rows on tracking `ce28e62d…` | 7 OVP-1 + 3 OVP-2 re-verification, `created_at ≥ 2026-12-10` | FK to tracking (pre-existing, kept) | Deleted |
| 2 | `logistics_schema.border_crossing_events` | `17dbf374-bf5a-4842-afd7-5769555d9336` (`border_event_id 669c94c3…`) | OVP-1 geofence detection | `border_transition_decisions` = 0 | Deleted |
| 3 | `logistics_schema.geofences` | `eb282936-fd2f-4842-8ec3-bdf0a5f2e269` | OVP-1 isolated fixture | No other references | Deleted |
| 4 | `logistics_schema.tracking_events` | `91c73180…`, `852c1101…`, `20da4e20…`, `d9a6f92b…`, `0991ef8b…` | 4 OVP-1 + 1 OVP-2, `created_at ≥ 2026-12-10` | None | Deleted |
| 5 | `logistics_schema.asset_assignments` | `40f2267b-ff2b-4328-9fea-bd288a0def5d` (`OVP1-ASG-20261210`) | OVP-1 fixture | Driver FK | Deleted |
| 6 | `logistics_schema.drivers` | `662fdca3-6d83-4dd5-be31-c8df7fd2cbf2` (`OVP1-DRV-20261210`) | OVP-1 fixture | Assignment (deleted first) | Deleted |
| 7 | `logistics_schema.contract_amendments` | `63fe309f-f604-44e3-bcae-d422c160c3e0` (`AMD-d5fe…`) | OVP-1 Area 4 | Contract FK (contract kept) | Deleted |
| 8 | `logistics_schema.recurring_contract_generations` | `f952f0d1-3026-4001-b45d-35f90d414c35` (period `2026-12`) | OVP-1 Area 5 | Recurring + child listing | Deleted first |
| 9 | `marketplace_schema.listings` | `cbd08836-63df-4211-a157-f232abeec9e0` | OVP-1 Area 5 child listing | No matches/offers/quotes | Deleted |
| 10 | `logistics_schema.recurring_contracts` | `06ed9e21-75ee-4aac-a45a-a200ce0c6bbe` | OVP-1 Area 5 | Generation + listing (deleted first) | Deleted |
| 11 | `logistics_schema.documents` family | document `c8a4a024…` / `document_id 5d63023f…`; version `1be0e453…`; linkage `a0b832c0…`; scan audit `bfaf2146…` | OVP-1 Area 7 (`ovp1-test.pdf`) | No approvals/ocr/signatures/expiry | Deleted (immutability trigger disabled per-transaction for the version row) |
| 12 | Storage objects | `booking/5d63023f…/ovp1-test.pdf`, `SHIPMENT/85d1bea3…/ovp1-test.pdf` | OVP-1 upload + one orphan upload | None | Removed via Storage API |
| 13 | `logistics_schema.negotiation_offers` | `75e6b495-efe0-4af1-8314-984a3bbaa953` | OVP-1 Area 6 | Thread FK | Deleted |
| 14 | `logistics_schema.negotiation_threads` | `4f7721ef-76af-4588-a142-88e25da76188` | OVP-1 Area 6 | Offer (deleted first) | Deleted |
| 15 | `logistics_schema.contracts` | `a38816b7-7561-4319-bcbb-976edcafeb24` | **Pre-existing** (booking `827194cf…`) | Booking, tracking, shipment (all kept) | **Restored**, not deleted |
| 16 | `logistics_schema.shipments` | `493e6b1c-d76b-4cc5-8051-810d8ed43185` | **Pre-existing** | Booking/tracking (kept) | **Corridor fields restored**, not deleted |

Dependency checks confirmed zero references from `border_transition_decisions`, `driver_identity_verifications`, `document_approvals`, `document_expiry_records`, `ocr_results`, `digital_signatures`, `dispute_cases`, `shipment_compliance_checks`, `matches`, `offers` or `quotes` to the deleted candidates.

---

## 5. Cleanup Execution and Affected Row Counts

Executed through the authorized `postgres` database-owner path (Windows Credential Manager credential, `postgres.cvdggspiudmudbbdkjrc`) using `psql --single-transaction` with `ON_ERROR_STOP=1`. Every delete was wrapped in a `DO` block asserting an exact `row_count`; any mismatch would have raised and rolled back the whole transaction.

| Step | Operation | Rows |
|---|---|---|
| 1 | Delete GPS samples | 10 |
| 2 | Delete border crossing event | 1 |
| 3 | Delete geofence | 1 |
| 4 | Delete OVP tracking events | 5 |
| 5 | Delete asset assignment | 1 |
| 6 | Delete driver | 1 |
| 7 | Delete contract amendment | 1 |
| 8 | Delete recurring generation | 1 |
| 9 | Delete child listing | 1 |
| 10 | Delete recurring contract | 1 |
| 11 | Delete document scan audit / linkage / version / document | 1 / 1 / 1 / 1 |
| 12 | Delete negotiation offer / thread | 1 / 1 |
| 13 | Restore contract `a38816b7…` (`version 1`, original `updated_by`, original `updated_at`) | 1 updated |
| 14 | Restore shipment `493e6b1c…` corridor fields to NULL and original `updated_at` | 1 updated |
| 15 | Remove Storage objects | 2 |

The transaction committed only after all assertions passed. Storage objects were then removed through the Storage API (service role); the bucket now lists zero objects.

---

## 6. Post-Cleanup Residual-State Verification

| Table | Rows after cleanup | Expected |
|---|---|---|
| `drivers` | 1 | Pre-existing only |
| `asset_assignments` | 1 | Pre-existing only |
| `geofences` | 0 | Clean |
| `gps_location_updates` | 0 | Clean |
| `gps_telemetry` | 0 | Clean |
| `border_crossing_events` | 0 | Clean |
| `border_transition_decisions` | 0 | Clean |
| `tracking_events` | 7 | Pre-existing only |
| `contract_amendments` | 0 | Clean |
| `recurring_contracts` | 0 | Clean |
| `recurring_contract_generations` | 0 | Clean |
| `documents` / versions / linkages / scan audit | 0 / 0 / 0 / 0 | Clean |
| `negotiation_threads` / offers | 0 / 0 | Clean |
| `storage.objects` (`nexcargo-documents`) | 0 | Clean |
| `logistics_corridors` | 3 | Unchanged |
| `tracking_events` created on/after 2026-12-10 | 0 | Clean |

Restored values:

- **Contract `a38816b7…`:** `version = 1`, `acceptance_status = ACTIVE`, `base_amount = 78000.00`, `updated_by = 666ed3aa…`, `updated_at = 2026-11-13 09:11:47.6627+00`.
- **Shipment `493e6b1c…`:** `corridor_id = NULL`, `corridor_assigned_at = NULL`, `corridor_assignment_method = NULL`, `corridor_assigned_by = NULL`, `updated_at = 2026-12-09 13:19:51.969199+00`.

Document immutability triggers were verified re-enabled after the transaction (`tgenabled = O` for both `trg_document_versions_immutable` and `trg_documents_immutability`).

---

## 7. Pre-Existing Fixture Preservation Evidence

| Fixture | State after cleanup |
|---|---|
| Driver `83ebe2a8-9ff0-42c6-a6cd-4bda518ca4c2` (`62dbf303…`) | Present, unchanged |
| Assignment `8232ea21-68e5-4d46-b40a-3c56fcb77e26` (`dfd6be6e…`, ACTIVE) | Present, unchanged |
| Booking `827194cf-185f-4ef3-b59b-61d5284bad46` | Present, `updated_at 2026-11-13` |
| Tracking record `ce28e62d-ded6-4dcf-8e3c-ba9febb0e4e7` | Present, DELIVERED |
| Shipment `493e6b1c-d76b-4cc5-8051-810d8ed43185` | Present, corridor fields NULL |
| Contract `a38816b7-7561-4319-bcbb-976edcafeb24` | Present, version 1 |
| Listing `f90bc869-0c51-4b0a-ba72-eae2f4b1436f` | Present, PUBLISHED, unchanged |
| 6 original tracking events on `ce28e62d…` | Present |
| 1 tracking event on foreign `7bd88d8e…` (created 2026-12-09, WP-8 reconciliation) | Present |
| 3 logistics corridors (`BEIRA`, `MAPUTO`, `NACALA`) | Present, active |

No pre-existing shipment, booking, tracking record, contract, user, transporter, listing or corridor was deleted.

---

## 8. Governance Identity Readiness

### 8.1 Findings

- `auth.users`: 15 users; 12 have the standard GoTrue `instance_id = 00000000-0000-0000-0000-000000000000`; 3 legacy seeded users have `instance_id = NULL`.
- The 3 NULL-instance users are `11111111…` (`shipper@test.nexcargo`), `22222222…` (`transporter@test.nexcargo`) and `33333333…` (`unrelated@test.nexcargo`), all created 2026-09-08.
- `app.platform_roles` contains only:
  - `11111111…` = `SUPER_ADMIN`
  - `33333333…` = `DISPATCHER`
- Both role-bearing users are among the NULL-instance set. All GoTrue-ready users hold no platform role.

### 8.2 Root cause (confirmed)

`POST /auth/v1/admin/generate_link` for `shipper@test.nexcargo`, `unrelated@test.nexcargo` and `transporter@test.nexcargo` returns:

```
500 {"code":"23505","message":"duplicate key value violates unique constraint \"users_email_partial_key\"","detail":"Key (email)=… already exists."}
```

GoTrue resolves users by `(instance_id, lower(email))`; with a NULL `instance_id` the lookup misses, so the admin link flow attempts an insert and collides with the unique partial index `users_email_partial_key ON auth.users (email) WHERE is_sso_user = false`. This is the actual reason governance sessions cannot be established, not a role or password problem.

### 8.3 Provisioning decision

No supported in-repo provisioning procedure exists for `auth.users.instance_id`; the only discovered path is the existing owner-level credential. Repairing it would mean updating Auth identity rows (setting `instance_id` to the GoTrue instance UUID) and is identity provisioning, explicitly outside this authorization. **No identity was modified and no governance session was manufactured.**

**Status:** Governance-only actions (e.g. `POST /api/logistics/[id]/compliance`) remain **BLOCKED** pending an LA decision on safe identity provisioning.

---

## 9. Reconciled OVP-1 Operational Test Results

Evidence classes are kept distinct: **A** = authenticated HTTP/API, **B** = authenticated RPC, **C** = live DB persistence, **T** = transactional/rolled-back, **M** = mocked/unit, **X** = blocked/unverified.

| Area | Result | Evidence |
|---|---|---|
| 1 — Offline sync | **PASS** | A+C: Driver `ACCEPTED` (`geofenceEvaluated=true`); replay `DUPLICATE_EVENT`; in-batch `DUPLICATE_IN_BATCH`; out-of-order accepted without geofence regression; foreign tracking `NO_ACTIVE_ASSIGNMENT`; invalid lat/long rejected. Root cause was the missing public RPC, fixed by 114. |
| 2 — Shipment list/detail | **PASS** | A: anonymous 401; shipper/transporter 200; unrelated/driver 200 with empty list; detail isolation and foreign/missing 404 non-leak confirmed. |
| 3a — Corridors/compliance | **PARTIAL** | A: corridors 200 (3), corridor assign 200 (`USER_CONFIRMED`), compliance GET 200; compliance POST 403 governance-only — **X blocked**. |
| 3b — Border PATCH | **PASS (transporter)** | OVP-1’s `404 BORDER_EVENT_NOT_FOUND` was a test-identifier error: it passed the business key `669c94c3…` instead of the primary key `17dbf374…`. OVP-2 PATCH with the PK as transporter returned 200 and persisted `VALIDATED/CLEARED`; driver 403 (route RBAC, role-less), shipper 403. |
| 4 — Contract amendment | **PASS** | A+C: shipper propose 201; shipper self-approval 403; transporter approval 200; contract version advanced to 2 and `CONTRACT_AMENDED` emitted. |
| 5 — Recurring contract | **PASS** | A+C: shipper create 201; generate 201 child listing `cbd08836…`; repeat period 409 `PERIOD_ALREADY_GENERATED`. |
| 6 — Negotiation | **PASS** | A+C: thread opened; offer 201; offeror self-decision 403; counterparty accept 200 (`ACCEPTED`). |
| 7 — Document upload | **PASS (fail-closed)** | A+C: anonymous 401; upload 201 with `status UPLOADED`, `scan_status PENDING`; download/preview blocked by scan gate. No CLEAN verdict is possible without a scanner. |
| 8 — GPS/geofencing | **PASS** | A+C: anonymous 401; shipper 403; foreign tracking 403; invalid coords 400; valid Driver point inside geofence 200, persisted, `BORDER_CHECKPOINT_REACHED` and border crossing event created. |

Corrections to the OVP-1 narrative:

- Area 1 was genuinely broken before migration 114 and genuinely fixed by it; OVP-2 re-confirmed the full accept/duplicate/out-of-order path.
- Area 3b’s recorded `404` was not an application defect; it was caused by using `border_event_id` instead of the row `id`. With the correct PK the endpoint works for the booking Transporter.
- The Driver (role-less) cannot exercise border PATCH through the API because the route’s RBAC gate rejects it before the RPC; the RPC itself would allow an assigned Driver. This is a route/RPC surface mismatch, not a security regression, and is carried forward as an observation.
- Governance compliance remains blocked; it was not and is not described as passed.

---

## 10. Regression Test Results

All commands run from `G:\NexCargo\nexcargov2\web`.

| Command | Result |
|---|---|
| `npx tsc --noEmit` | Exit 0 (0 errors) |
| `npx vitest run` on `i8-wp2`, `i8-wp3`, `i8-wp4`, `i8-wp5`, `i8-wp6`, `i8-wp7-wp8` tests | Exit 0 — 6 files, 77 tests passed |
| `npx vitest run` (full suite) | Exit 0 — 155 files, 3208 tests passed |

Lint was not run: repo-wide lint debt is pre-existing and explicitly out of scope for this work package.

---

## 11. Remaining Operational Limitations and External Dependencies

1. **Governance identity provisioning (blocker):** `11111111…` (SUPER_ADMIN) and `33333333…` (DISPATCHER) cannot authenticate because `auth.users.instance_id` is NULL. Requires an LA-authorized Auth data repair.
2. **Migration-history gap:** migration 114 is applied and live but has no `supabase_migrations.schema_migrations` row. Recommend recording it under LA direction.
3. **Malware scanning:** no approved provider/execution environment. Uploads remain `PENDING` and downloads fail closed. Cannot verify a CLEAN path.
4. **Native mobile outbox:** no native client exists; only server-side offline-sync replay is verified.
5. **Real external GPS ingestion:** only API-delivered device payloads were validated; no physical device integration.
6. **Driver-facing border PATCH:** the RPC permits an assigned Driver, but the API route’s `border_record` RBAC rejects role-less Drivers. Needs a product/authorization decision if Driver self-reporting is required.
7. **`service_role` wrapper execution:** denied because the inner `logistics_schema.driver_owns_tracking` is not granted to `service_role`. Fail-closed and unused; note only.
8. **Production/I-14 readiness:** not assessed; all evidence is development-environment only.

---

## 12. Final Recommendation

**CONDITIONAL CLOSURE of I-8.**

Reasons:

- WP-1–WP-8 are implementation-accepted, and migration 114 is correct and genuinely resolves the only observed runtime defect blocking offline sync.
- The principal authenticated operational workflows pass with live persistence evidence, and the development database has been reconciled: all OVP-1/OVP-2 test data is removed, contract `a38816b7…` and shipment `493e6b1c…` are restored, and all pre-existing fixtures remain intact.
- Closure is conditional because the governance-only compliance workflow could not be executed without an LA-authorized identity repair, and because the scanner, native outbox and external GPS integrations remain external dependencies that prevent an operational-readiness claim.
- Production readiness under I-14 is explicitly out of scope and is not claimed.

**Stopping point:** no commit, push, deployment or new implementation was performed. I-8 closure, the governance-identity repair, migration-114 history recording and any I-9 commencement await LA direction.

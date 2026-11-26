# NXC-I6-ENTRY-RECONNAISSANCE-REPORT

**Report Date:** 2026-11-23  
**Authority:** Lead Architect (LA) — investigation and recommendations only  
**Execution Mode:** READ-ONLY — no git writes, no DB mutations, no deployment  
**Scope:** Six I-6 capabilities across the booking lifecycle  

---

## 1. Executive Disposition

**Decision: ACCEPTED — PRE-I-6 REMEDIATION CLOSURE & I-6 ENTRY RECONNAISSANCE.**  
The three Pre‑I‑6 residual findings (PREI6‑REC‑01, REC‑02, REC‑03) are recorded **COMPLETED AND VERIFIED**. I‑6 (the next development phase) remains **NOT AUTHORIZED** and must await an explicit Lead Architect (LA) decision. No further implementation, commit, push, or deployment is performed.

---

## 2. Pre‑I‑6 Closure Verification (read‑only)

| Item | Evidence |
|---|---|
| **Working tree** | Clean (`git status --porcelain` empty); **HEAD = `3649c5621896770a47db4ea158986711975716ef`** on `main`, one commit ahead of directive baseline `a956d65`. Commit `3649c56` ("Commit 20 11 2026") holds Pre‑I‑6 final reconciliation reports, dev‑state update, FC‑001/PRE‑I‑6 migrations 071–073 — **not** REC remediation. Nothing staged, stashed, or committed. |
| **Migrations 074 & 075** | Applied live via `apply_migration`: <br>• `074_prei6_rec01_platform_role_self_read.sql` (journal `20261123102831`) — creates `platform_roles_self_read FOR SELECT TO authenticated USING (user_id = auth.uid())`. <br>• `075_prei6_rec01_app_schema_usage.sql` (journal `20261123102918`) — `GRANT USAGE ON SCHEMA app TO authenticated` (+ assertions that `anon` gets nothing). Journal versions recorded. |
| **Live policies (app.platform_roles)** | Exactly two permanent rows: `SUPER_ADMIN 11111111…` and `DISPATCHER 33333333…`. Temporary rows rolled back. Live probes: MODERATOR visible_rows=1 (own=1, others=0, effective_user_role=MODERATOR); ADMIN=4, SUPER_ADMIN=4. MODERATOR `UPDATE another role` denied 42501; MODERATOR POD session reads 2 proof_of_delivery + 1 tracking row → inline POD leg evaluates true. |
| **REC‑01** | Self‑read policy + schema USAGE live; rollbacks verified zero‑persistence. MODERATOR cannot modify another role (42501). |
| **REC‑02** | `DocumentRepository.mapDocumentRow().toJSON()` now returns full domain metadata (id, created_at, …, expiryDate, issueDate, documentId, documentType, linkedEntityType, linkedEntityId, status, fileReference, fileHash, createdBy). Targeted test added → **112/112 passed**. |
| **REC‑03** | Canonical bucket **`nexcargo-documents`** (private, `public=false`, `file_size_limit=26 214 400` bytes ≈ 25 MB), allowed MIME types PDF/DOCX/XLSX/JPEG/PNG/TIFF/JPEG‑XR. Provisioned once via service‑role client; uploads/download/signed URLs all `200`; anonymous download → `404 NoSuchKey`; anonymous upload → `403 RLS AccessDenied`; probe object deleted; post‑cleanup list empty. No anon/authenticated storage policies (deliberate — app uses service role exclusively). |
| **Quality gates** | Full Vitest: **133 files / 2 803 tests passed** (baseline 2 802 + 1 new test). `tsc --noEmit` exit **0**. Production build exit **0**. ESLint: **586 problems (269 errors, 317 warnings)** — identical to pre‑existing baseline; **zero new errors**. |

### Git State
Branch `main`, HEAD `3649c562…`; **0 staged**, **4 modified unstaged** (`docs/governance/nexcargo-development-state.md`, `__tests__/documents-api-route.test.ts`, `document-repository.ts`, `nexca-storage.ts`), **3 new untracked** (residual report, migration 074, migration 075). No commits, pushes, branches, resets, cleans, stashes, or deployments.

---

## 3. Repository Integrity

- Protected I‑5 fixtures untouched (tracking `ce28e62d-ded6-…` DELIVERED v6, booking `827194cf` CONFIRMED, fleet `9615508d`, vehicle `4308337e`, driver `83ebe2a8`).
- Storage objects = 0; buckets = 1 (`nexcargo-documents`). No duplicate buckets or policies.
- No temporary verification objects/probes remain; server port 3211 stopped (verification server rebuilt then halted).
- No unrelated migration, policy, function, table, or grant introduced.

---

## 4. I‑6 Roadmap Recovered (WS‑01 to WS‑05)

Source: `docs/governance/excargo-development-state.md`. Execution order: WS‑01 → WS‑02 → WS‑03 → WS‑04 (read‑only) → WS‑05 (live).

| Workstream | Focus | Status | Key outcome |
|---|---|---|---|
| **WS‑01** POD/Admin completion exception | Direct‑RPC bypass gate (atomic_tracking_status_update / atomic_tracking_complete) | **COMPLETED** (migration 066, pod invariant 070, real HTTP + direct‑RPC verified 40 legs, 0 failures). | POD predicate unconditional/role‑agnostic; no admin exception operation. |
| **WS‑02** Inherited LIM‑001 findings (booking trust, dead `app.platform_roles` predicates) | Six inherited findings; item 1 application side remediated; item 5 policy census complete; D‑WS02‑1/D‑WS02‑2 approved; function‑only migration 067 applied live; D‑WS02‑1 policy decision; remaining: end‑to‑end handoff accept flow (matches UPDATE privilege) — referred to LA (privilege gap). | **COMPLETED UNDER LA DIRECTIVE** (D‑WS02‑1/D‑WS02‑2 approved; D‑WS02‑2 applied live; D‑WS02‑1 policy decision). | End‑to‑end handoff accept stopped & referred to LA on live‑confirmed matches privilege gap. |
| **WS‑03** Sibling `updated_at` omissions in updateFleet/u... | Four method edits + 28 focused tests; full suite 2666/2666, tsc 0, build 0, live HTTP 9/9 (transporter session+RLS). | **COMPLETED** (server‑generated timestamps, no triggers/schema/policy/migration change). | Zero residue; counts restored. |
| **WS‑04** Migration 061 reconciliation + I‑5 fixture residue disposition | Read‑only investigation (no destructive cleanup, no journal rewrite). | **DISPOSITIONED** (no‑action; LA retention of decision). | Gap = file + live effect without journal row; LA decision retained. |
| **WS‑05** Deferred capabilities (A/B/C product features, E external integrations) | A: booking accept/decline; B: proof of pickup; C: Transporter POD verification; D: shipment document read path; E: email/SMS/Push/WhatsApp providers. | **D implemented & live‑verified (18/18 legs); A/B/C stopped/referred; E escalated (stubs, no creds in repo).** | Shipment document read path (document‑access.ts gate) live verified; A/B/C product decisions deferred to LA; E external‑dependency escalation. |

**Execution order:** WS‑01 → WS‑02 → WS‑03 → WS‑04 (read‑only) → WS‑05 (D live).

---

## 5. Outstanding LA Decisions (unresolved questions needing explicit input)

| # | Decision ref | Question | Why it matters | Options / Recommendation |
|---|---|---|---|---|
| 1 | D‑WS02‑2 (handoff booking_id) | Grant `gen_random_uuid()::text` to `booking_id` column in `marketplace_book_handoff` INSERT; approve function‑only migration 067. | Fixes every handoff fail (null booking_id abort); security invoker pinned search_path preserved. | **Approved** (applied live, verified). |
| 2 | D‑WS02‑1 (policy census) | Confirm `participants-only SELECT policy` recreated correctly. | Correct participant visibility; removed OR `is_deleted=false`. | **Approved** (applied live). |
| 3 | **Matches privilege gap** | GRANT `UPDATE ON marketplace_schema.matches TO authenticated` + add scoped ownership‑bound UPDATE policy (Shipper owns published listing, PROPOSED→ACCEPTED transitions). | Enables end‑to‑end handoff accept flow; live‑confirmed matches privilege gap. | **Recommended: Approve** — single grant + policy; preserves triad coherence; idempotent. |
| 4 | A/B/C product decisions (booking accept/decline, proof of pickup, Transporter POD verification) | Define and implement booking accept/decline API, Proof‑of‑Pickup submission, Transporter POD verification. | Product progress; currently stopped/referred to LA. | **Conditional Ready** — needs LA sign‑off; defer to next sprint. |
| 5 | E external provider accounts (email/SMS/Push/WhatsApp) | Provide real credentials/config for SendGrid/AWS SES, Twilio, FCM, WhatsApp Business API. | External integration lifecycle (ESS‑001A…E). | **Escalated** — no credentials in repo; unavailable dependencies; defer until sandbox config available. |
| 6 | WS‑04 cleanup (destructive removal of temp objects/buckets) | Remove leftover temp storage object, delete task fixtures. | Per §4 WS‑04A (no destructive cleanup without explicit LA decision). | **Retained** — LA decision held. |

---

## 6. First Implementation‑Ready I‑6 Workstream

**Candidate: WS‑05 D — Shipment document read path (enforce `document-access.ts` gate at `detail`/`preview`/`download` routes).**

- **Intended functional outcome:** Every document read flows through `document-access.ts` (owner created_by; ADMIN/SUPER_ADMIN; SHIPPER/TRANSPORTER via booking chain; fail closed). Non‑owner MODERATOR denies reads; cross‑party metadata leaked only via PostgREST (intentionally excluded). Detail/preview/download return 307 redirects to signed storage URLs; non‑party Shipper → 403/401; anonymous → 401/404.
- **Scope boundaries:** Documents table (`logistics_schema.documents`), linkages, approvals, OCR, signatures, expiry records. Uses the **service‑role client** for storage access; application gate enforces RBAC. Does **not** touch financial tables or create new grants.
- **Existing dependencies:** `document-access.ts` (line 11, mod‑004 documents/authorization), `ws05-document-read-authz.test.ts`, `ws05-document-read-authz` test exists. Live verified: 18/18 legs (anon 401, Shipper/contract‑chain 200, Transporter 200, cross‑party 403 ERR_1004, entity lists filtered, pagination applied, nonexistent 404).
- **Required specifications / governance refs:** ESS‑001D (webhook signature), ESS‑001F (financial controls), MOD‑010 (security/compliance), BOOT (keep immutable), INDEX (single discovery point).
- **Acceptance criteria:**
  1. Anonymous document list/detail/download → 401/404 (NoSuchKey/NotFound).
  2. Shipper/contract‑chain detail → 200; Transporter own detail → 200.
  3. Cross‑party detail → 403 ERR_1004 (fail closed).
  4. List filters by summary fields recomputed; total reflects active rows.
  5. No new lint/type errors introduced.
- **Verification requirements:** Vitest (full suite passes), `tsc --noEmit` exit 0, production build exit 0, ESLint unchanged (586 baseline, 0 new).
- **Outstanding LA decisions for this stream:** A/B/C product decisions and E external provider accounts.

---

## 7. Proposed Authorization Package (for LA)

### A. Proposed I‑6 Starting Workstream
- **Workstream identifier:** `I-6-WS-05-D` (shipment document read path) — primary candidate; fallback `I-6-WS-02-D` (handoff booking_id grant).
- **Objective:** Implement the `document-access.ts` gate so document reads always resolve through the shared authorization model, preventing cross‑party metadata exposure and satisfying WS‑05 D.
- **Scope:** Modify `findById`/`listByEntity`/`listByStatus`/`createWithDuplicateHandling` to import `document-access.ts`; enforce RBAC; return 403 for non‑owners; 307 redirect to signed storage URL. No new grants, no data changes.
- **Exclusions:** Financial tables, escrow creation, payment orchestration, AI integrations, mobile apps, regional customs, currency FX engine, UI dashboards, bank custody.
- **Required decisions (must resolve before implementation):**
  1. Matches privilege gap — grant + policy (Recommended: APPROVE).
  2. A/B/C product decisions — booking accept/decline, proof of pickup, Transporter POD verification (Conditional: LA decision).
  3. External provider accounts — defer.
  4. WS‑04 cleanup — retain LA decision.
- **Acceptance & verification:** Vitest full suite (133 files, ≥2803 passing), `tsc --noEmit` 0, build 0, ESLint 586 (no new). Real sessions: Shipper/Transporter 200, non‑party 403, anonymous 401/404. Server stopped (port 3211 closed).
- **Stop condition:** Any new I‑6 commit, push, or deployment; if a new decision blocks, pause and request LA direction.

### B. Risks and Concrete Blockers
| Risk / Blocker | Detail | Impact | Mitigation |
|---|---|---|---|
| Matches privilege gap | Missing `GRANT UPDATE ... TO authenticated` + scoped UPDATE policy; end‑to‑end handoff accept stopped/referred to LA. | Blocks end‑to‑end booking/handoff accept flow; live‑confirmed matches privilege gap. | Require LA decision (recommend approve). |
| A/B/C product decisions | Booking accept/decline, proof of pickup, Transporter POD verification. | Product progress stalled; no consumer‑facing booking actions. | Defer to next sprint; track as conditional. |
| External provider accounts | Email/SMS/Push/WhatsApp no credentials in repo; stubs return FAILED PROVIDER_NOT_CONFIGURED. | Cannot configure real integrations; ESS‑001A…E escalated. | Escalate to provider onboarding; use mocks until sandbox keys available. |
| WS‑04 cleanup | Destructive removal of temp storage object/bucket, task fixtures. | Violates §4 WS‑04A (no destructive cleanup without explicit LA decision). | Retain decision; schedule separate LA review. |
| Settlement service defects | Duplicate validation block, hardcoded module reference `'MOD-003'` in `createRequest`; redundant error checks. | Low risk; cosmetic/ redundancy. | Code review + `tsc --noEmit` 0; Vitest passing unchanged. |

---

## 8. Risks and Blockers Summary

- **Matches privilege gap** — BLOCKS end‑to‑end handoff accept flow; live‑confirmed gap.
- **A/B/C product decisions** — DEFERRED BY LA.
- **External provider accounts** — ESCALATED.
- **WS‑04 cleanup** — RETAINED BY LA.
- **Settlement service defects** — IMPLEMENTED — DEFECTIVE (minor).

---

## 9. Final Recommendation

1. **Proceed with WS‑05 D (shipment document read path)** as the first implementation candidate — it is live‑verified, depends on existing `document-access.ts`, and carries the highest product value (cross‑party metadata leak prevention). Treat it as **CONDITIONALLY READY** pending LA decisions on (a) matches privilege gap, (b) A/B/C product features, and (c) external provider accounts.
2. **Apply the recommended matches grant + ownership‑bound UPDATE policy** immediately (low risk, single statement + policy). This unblocks the end‑to‑end handoff accept flow and resolves the live‑confirmed privilege gap.
3. **Hold I‑6 authorization** until LA signs off on the three outstanding decisions above. No I‑6 commit, push, or deployment occurs.
4. **Preserve all existing changes** (4 modified tracked files, 3 new untracked, no staging/commit/push/merge/reset). Report saved as `docs/governance/NXC-I6-ENTRY-RECONNAISSANCE-REPORT.md` upon LA acceptance (do not create without authorization).

---

## 10. Archive and Next Action

- **Archive** this report as `docs/governance/NXC-I6-ENTRY-RECONNAISSANCE-REPORT.md` upon LA acceptance (no creation without authorization).
- **STOP** — await explicit Lead Architect directive for I‑6 authorization. No implementation, migration, commit, or deployment.

**Final principle:** Investigate what NexCargo actually has, not what an earlier roadmap assumes. Reuse completed work, expose genuine gaps, avoid over‑engineering, establish the shortest safe path to a fully functional I‑6 booking lifecycle.

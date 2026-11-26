# NXC-PREI6-RESIDUAL-FINDINGS-REMEDIATION-REPORT

**Directive:** Pre-I-6 Residual Findings Remediation Continuation Directive
**Authority:** Lead Architect (LA)
**Date:** 2026-11-23
**Environment:** Antigravity / OpenCode + DeepSeek V4.1 Flash
**Workspace:** `G:\NexCargo\nexcargov2`
**Branch:** `main`
**Baseline HEAD stated by directive:** `a956d650e896c55a2f2543bb998c8edcc24dc69a`
**HEAD at resumption:** `3649c5621896770a47db4ea158986711975716ef`

---

## 1. Recovered State and Discrepancy Resolution

The mandatory read-only recovery found a working tree that was **clean** (`git status --porcelain` empty), with `HEAD = 3649c5621896770a47db4ea158986711975716ef`, one commit ahead of the directive baseline `a956d65`. The intervening commit is `3649c56 "Commit 20 11 2026"`, which contains the Pre-I-6 final reconciliation reports, the Development State update, and the FC-001/PRE-I-6 migrations 071–073 — not remediation of REC-01/02/03. `origin/main` is at the same commit; nothing was staged or stashed.

No file matching `*RESIDUAL*` existed, and no `NXC-PREI6-RESIDUAL-FINDINGS-REMEDIATION-REPORT.md` existed. Live inspection confirmed:

| Finding | State at resumption | Evidence |
|---|---|---|
| PREI6-REC-01 | **NOT STARTED** | `app.platform_roles` had only `platform_roles_admin`; `authenticated` had no `USAGE` on schema `app`; MODERATOR inline RLS legs could not resolve. |
| PREI6-REC-02 | **NOT STARTED** | `Document.toJSON()` still emitted only `id`, `created_at`, `updated_at`, `version`. |
| PREI6-REC-03 | **NOT STARTED** | `storage.buckets` returned `[]`; `storage.objects` count 0. |

**Discrepancy disposition:** the baseline/HEAD difference is the already-committed reconciliation work described in `NXC-PREI6-FINAL-READINESS-REPORT.md` and ledger row `NXC-PREI6-FINAL-001`. It contains no REC-01/02/03 remediation. No completed work was repeated, and no Git object was rewritten.

---

## 2. Work Performed During Continuation

### PREI6-REC-01 — Moderator platform-role visibility

**Root cause confirmed live:** the 051 grant of `SELECT` on `app.platform_roles` was not sufficient. Schema `app` had no `USAGE` grant for `authenticated`, and RLS still restricted the table to `ADMIN`/`SUPER_ADMIN`. A MODERATOR session therefore could not resolve its own governance row, so every inline `EXISTS (SELECT 1 FROM app.platform_roles ...)` leg was unsatisfiable.

**Correction (two additive migrations, no rewrites, no duplicate policies/functions):**

1. `web/src/infrastructure/migrations/074_prei6_rec01_platform_role_self_read.sql` — creates exactly one new policy:

   ```sql
   CREATE POLICY platform_roles_self_read
     ON app.platform_roles FOR SELECT
     TO authenticated
     USING (user_id = auth.uid());
   ```

   The existing `platform_roles_admin FOR ALL` policy is retained unchanged. Because permissive policies are OR-ed, a caller may read its own row, while only ADMIN/SUPER_ADMIN can read or mutate other rows. The new policy is `FOR SELECT` only, so it grants no INSERT/UPDATE/DELETE.

2. `web/src/infrastructure/migrations/075_prei6_rec01_app_schema_usage.sql` — `GRANT USAGE ON SCHEMA app TO authenticated`, required for policy expressions to resolve `app.platform_roles`. No object other than `app.platform_roles` is granted, and `anon` receives nothing.

Applied live through Supabase `apply_migration`:

| Journal version | Name |
|---|---|
| `20261123102831` | `prei6_rec01_platform_role_self_read` |
| `20261123102918` | `prei6_rec01_app_schema_usage` |

**Live verification (transaction-local role/JWT simulation, rolled back; zero residue):**

| Actor | Rows visible | Own row | Other users' rows | `effective_user_role()` | Result |
|---|---:|---:|---:|---|---|
| MODERATOR (`84a253d4…`) | 1 | 1 | 0 | `MODERATOR` | PASS |
| ADMIN (`67ecbba9…`) | 4 | 1 | 1 | `ADMIN` | PASS |
| SUPER_ADMIN (`11111111…`) | 4 | 1 | 3 | `SUPER_ADMIN` | PASS |

Additional live checks:

- MODERATOR `UPDATE` of another user's role: **denied 42501** (`permission denied for table platform_roles`) — no UPDATE privilege and no self-update policy.
- MODERATOR session reading POD: **2 rows visible** (`proof_of_delivery` total 2) and tracking **1 row visible**; the inline POD governance leg now evaluates true. Previously the same actor read 0 POD rows and POD verification returned 409.
- No marketplace policy, function, grant or table was modified.

**Status: COMPLETED AND VERIFIED.**

### PREI6-REC-02 — Document metadata serialization

`DocumentRepository.mapDocumentRow()` now serializes the full document metadata through `toJSON()`, preserving the existing base fields and adding `documentId`, `documentType`, `linkedEntityType`, `linkedEntityId`, `status`, `fileReference`, `fileHash`, `createdBy`, and optional `expiryDate`/`issueDate`.

Files changed:

- `web/src/modules/mod-004-documents/infrastructure/repositories/document-repository.ts`
- `web/src/modules/mod-004-documents/__tests__/documents-api-route.test.ts` (one targeted test added)

`document-access.ts`, route authorization order, and all authorization boundaries were left unchanged.

**Status: COMPLETED AND VERIFIED.**

### PREI6-REC-03 — Storage bucket provisioning

Live project had **no bucket at all**. The canonical private bucket was provisioned once through the Storage API using the service-role credential already configured for the application:

- Bucket name: **`nexcargo-documents`** (not `nexcargow-documents`)
- Public: **false**
- File size limit: **26,214,400 bytes (25 MB)**
- Allowed MIME types: PDF, DOCX, XLSX, JPEG, PNG, TIFF, JPEG-XR (`image/vnd.ms-photo`)
- Storage policies for `anon`/`authenticated`: **none** (deliberate). All application storage operations use the service-role client; creating authenticated object policies would bypass the application `document-access.ts` gate.

The misleading `nexcargow-documents` text in three `nexca-storage.ts` operator error messages was corrected to the canonical name (message text only; no behavior change).

**Live verification:**

| Leg | Result |
|---|---|
| Bucket listing after provisioning | `nexcargo-documents`, `public=false`, 25 MB, expected MIME list |
| Authorized upload (service role) | 200 |
| Authorized download (service role) | 200, content match |
| Authorized signed URL + download | 200, content match |
| Anonymous download (anon key) | 404 / `NoSuchKey` (denied) |
| Anonymous upload (anon key) | 403 / RLS violation (denied) |
| Probe object cleanup | 200, list `[]` |
| Bucket object count after cleanup | 0 |

**Status: COMPLETED AND VERIFIED.**

---

## 3. Quality Gates

All gates were rerun against the final working tree because source files changed during this continuation.

| Gate | Command | Exit | Result | Log |
|---|---|---:|---|---|
| Vitest (targeted) | `npx vitest run src/modules/mod-004-documents/__tests__/documents-api-route.test.ts src/__tests__/ws05-document-read-authz.test.ts` | 0 | 2 files / 112 tests passed | `…\Temp\opencode\prei6-rec\vitest-targeted.log` |
| Vitest (full) | `npx vitest run` | 0 | **133 files / 2,803 tests passed** (baseline 2,802 + 1 new test) | `…\Temp\opencode\prei6-rec\vitest-full.log` |
| TypeScript | `npx tsc --noEmit` | 0 | 0 errors | `…\Temp\opencode\prei6-rec\tsc.log` |
| Production build | `npm run build` | 0 | Compiled; 72/72 static pages generated | `…\Temp\opencode\prei6-rec\build.log` |
| ESLint | `npm run lint` | 1 | **586 problems (269 errors, 317 warnings)** — exactly the pre-existing baseline; no new lint errors from this work | `…\Temp\opencode\prei6-rec\lint.log` |

Lint remains a historical repository-wide debt item, unchanged by this remediation.

---

## 4. Cleanup and Environment Integrity

- `app.platform_roles`: exactly the two permanent seed rows remain (`SUPER_ADMIN 11111111…`, `DISPATCHER 33333333…`). All verification role rows were transaction-local and rolled back.
- `storage.buckets`: exactly one row, `nexcargo-documents`, private, 25 MB.
- `storage.objects`: 0 rows; the probe object was removed.
- `storage` policies: unchanged (none).
- Protected I-5 fixtures were not read for mutation and were not modified.
- No unrelated migration, policy, function, table, or grant was introduced.

---

## 5. Remaining Limitations

1. Storage authorization is intentionally service-role-only at the Storage layer; document authorization remains in `document-access.ts`. This is deliberate to avoid weakening the application gate.
2. Repository-wide ESLint debt (586 findings) is pre-existing and out of scope.
3. MODERATOR document metadata access continues to be mediated by the application gate (per WS-05 D), not by the RLS change; REC-01 only restores database-level role resolution.
4. This remediation does not authorize or begin I-6.

---

## 6. Final Status

| Finding | Status |
|---|---|
| PREI6-REC-01 | **COMPLETED AND VERIFIED** |
| PREI6-REC-02 | **COMPLETED AND VERIFIED** |
| PREI6-REC-03 | **COMPLETED AND VERIFIED** |

---

## 7. Git State

`HEAD` remains `3649c5621896770a47db4ea158986711975716ef` on `main`. No commit, stage, push, rebase, merge, reset, clean, or deployment was performed.

Working-tree changes from this continuation:

```
 M web/src/modules/mod-004-documents/__tests__/documents-api-route.test.ts
 M web/src/modules/mod-004-documents/infrastructure/repositories/document-repository.ts
 M web/src/modules/mod-004-documents/infrastructure/storage/nexca-storage.ts
?? web/src/infrastructure/migrations/074_prei6_rec01_platform_role_self_read.sql
?? web/src/infrastructure/migrations/075_prei6_rec01_app_schema_usage.sql
```

**I-6 remains strictly unauthorized. Work stops here for Lead Architect review.**

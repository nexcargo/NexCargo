// NexCargo I-8 Stage C - WP-5 document safety tests.
//
// EVIDENCE CLASS:
// - Scanner and policy tests are unit tests: the default adapter is asserted to
//   fail closed because no approved provider exists.
// - Route tests use a mocked repository/auth/storage boundary. They prove the
//   application gate, not live storage or live RLS.
// - Migration-contract tests are static and pin the database trust/immutability
//   triggers. Live transactional verification is recorded in the Stage C report.

import { describe, it, expect, vi, beforeEach } from 'vitest';
import { NextRequest } from 'next/server';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const h = vi.hoisted(() => ({
  authReject: null as Error | null,
  accessAllowed: true,
  document: null as Record<string, unknown> | null,
}));

vi.mock('@/lib/supabase/api-auth', () => ({
  assertApiAuthorization: vi.fn(async () => {
    if (h.authReject) throw h.authReject;
    return {
      userId: 'user-001',
      email: 'party@example.test',
      role: 'SHIPPER',
      marketplaceRole: 'SHIPPER',
      platformRole: null,
      delegation: null,
    };
  }),
}));

vi.mock('@/modules/mod-004-documents/infrastructure/authorization/document-access', () => ({
  verifyDocumentAccess: vi.fn(async () => h.accessAllowed),
}));

vi.mock('@/modules/mod-004-documents/infrastructure/repositories/document-repository', () => ({
  DocumentRepository: class {
    async findById() {
      return h.document;
    }
  },
}));

vi.mock('@/modules/mod-004-documents/infrastructure/storage/nexca-storage', () => ({
  getFileUrl: vi.fn(async () => 'https://signed.example.test/document'),
}));

function makeDocument(scanStatus: string) {
  return {
    documentId: 'doc-001',
    documentType: 'BILL_OF_LADING',
    linkedEntityType: 'booking',
    linkedEntityId: 'booking-001',
    createdBy: 'user-001',
    fileReference: 'booking/booking-001/doc-001/file.pdf',
    fileHash: 'abc123',
    scanStatus,
  };
}

async function callDownload() {
  const mod = await import('@/app/api/documents/[id]/download/route');
  const req = new NextRequest('http://localhost/api/documents/doc-001/download');
  const res = await mod.GET(req, { params: Promise.resolve({ id: 'doc-001' }) } as never);
  return res;
}

async function callPreview() {
  const mod = await import('@/app/api/documents/[id]/preview/route');
  const req = new NextRequest('http://localhost/api/documents/doc-001/preview');
  const res = await mod.GET(req, { params: Promise.resolve({ id: 'doc-001' }) } as never);
  return res;
}

beforeEach(() => {
  h.authReject = null;
  h.accessAllowed = true;
  h.document = makeDocument('PENDING');
});

describe('I-8 WP-5 - fail-closed scan adapter', () => {
  it('reports that no provider is available and rejects instead of pretending success', async () => {
    const { getDocumentScanner, DocumentScanningUnavailableError } = await import(
      '@/modules/mod-004-documents/infrastructure/security/document-scanner'
    );

    const scanner = getDocumentScanner();
    expect(scanner.available).toBe(false);
    expect(scanner.engine).toBe('unavailable');

    await expect(
      scanner.scan({
        documentId: 'doc-001',
        file: new Blob(['data']),
        fileName: 'file.pdf',
        fileHash: 'abc123',
      }),
    ).rejects.toBeInstanceOf(DocumentScanningUnavailableError);
  });
});

describe('I-8 WP-5 - download scan policy', () => {
  it('only permits CLEAN documents', async () => {
    const { isDocumentDownloadable } = await import(
      '@/modules/mod-004-documents/infrastructure/security/document-scan-policy'
    );

    expect(isDocumentDownloadable({ scanStatus: 'CLEAN' })).toBe(true);
    expect(isDocumentDownloadable({ scanStatus: 'PENDING' })).toBe(false);
    expect(isDocumentDownloadable({ scanStatus: 'REJECTED' })).toBe(false);
    expect(isDocumentDownloadable({ scanStatus: 'ERROR' })).toBe(false);
    expect(isDocumentDownloadable({ scanStatus: null })).toBe(false);
    expect(isDocumentDownloadable({})).toBe(false);
  });
});

describe('I-8 WP-5 - download/preview routes fail closed', () => {
  it.each(['PENDING', 'REJECTED', 'ERROR'])('refuses download while scan_status is %s', async (status) => {
    h.document = makeDocument(status);
    const res = await callDownload();
    expect(res.status).toBe(409);
    const body = (await res.json()) as Record<string, any>;
    expect(body.data.code).toBe('ERR_1005');
    expect(body.data.error).not.toContain('signed.example.test');
  });

  it('refuses preview while scan_status is PENDING', async () => {
    h.document = makeDocument('PENDING');
    const res = await callPreview();
    expect(res.status).toBe(409);
  });

  it('redirects to a signed URL only for a CLEAN document', async () => {
    h.document = makeDocument('CLEAN');
    const res = await callDownload();
    expect([302, 307]).toContain(res.status);
    expect(res.headers.get('location')).toBe('https://signed.example.test/document');
  });

  it('still denies an unauthorized caller even when the document is CLEAN', async () => {
    h.document = makeDocument('CLEAN');
    h.accessAllowed = false;
    const res = await callDownload();
    expect(res.status).toBe(403);
  });

  it('returns 401 without a session', async () => {
    h.authReject = new Error('UNAUTHORIZED');
    const res = await callDownload();
    expect(res.status).toBe(401);
  });

  it('returns 404 when the document does not exist', async () => {
    h.document = null;
    const res = await callDownload();
    expect(res.status).toBe(404);
  });
});

describe('I-8 WP-5 - migration contract (static)', () => {
  const sql = readFileSync(
    resolve(__dirname, '../infrastructure/migrations/107_i8_wp5_document_safety.sql'),
    'utf8',
  );
  const executable = sql
    .split('\n')
    .filter((line) => !line.trimStart().startsWith('--'))
    .join('\n')
    .toLowerCase();

  it('adds the explicit PENDING/CLEAN/REJECTED/ERROR scan lifecycle', () => {
    expect(executable).toContain("scan_status varchar(20) not null default 'pending'");
    expect(executable).toContain('documents_scan_status_check');
    expect(executable).toContain("check (scan_status in ('pending', 'clean', 'rejected', 'error'))");
    expect(executable).toContain('scan_engine');
    expect(executable).toContain('scanned_at');
  });

  it('blocks trusted lifecycle states without a CLEAN verdict', () => {
    expect(executable).toContain('enforce_document_scan_gate');
    expect(executable).toContain("new.status in ('validated', 'active', 'approved', 'signed')");
    expect(executable).toContain("new.scan_status <> 'clean'");
    expect(executable).toContain('document_scan_required');
    expect(executable).toContain('document_scan_evidence_required');
  });

  it('makes document versions append-only at the database boundary', () => {
    expect(executable).toContain('enforce_document_version_immutability');
    expect(executable).toContain('before update or delete on logistics_schema.document_versions');
    expect(executable).toContain('document_version_immutable');
  });

  it('locks approved/signed document identity and content references', () => {
    expect(executable).toContain('enforce_document_immutability');
    expect(executable).toContain("old.status in ('approved', 'signed')");
    expect(executable).toContain('new.file_reference is distinct from old.file_reference');
    expect(executable).toContain('new.file_hash is distinct from old.file_hash');
    expect(executable).toContain('document_immutable');
  });

  it('records an append-only scan audit trail', () => {
    expect(executable).toContain('create table if not exists logistics_schema.document_scan_audit');
    expect(executable).toContain('audit_document_scan_change');
    expect(executable).toContain('after insert or update on logistics_schema.documents');
    expect(executable).toContain('alter table logistics_schema.document_scan_audit enable row level security');
  });

  it('does not introduce OCR, customs or expiry automation in this package', () => {
    expect(executable).not.toContain('ocr_');
    expect(executable).not.toContain('customs');
    expect(executable).not.toContain('expiry_automation');
  });
});

describe('I-8 WP-5 - route wiring (static pins)', () => {
  const root = resolve(__dirname, '..');
  const read = (rel: string) => readFileSync(resolve(root, rel), 'utf8');

  it('upload calls the scanner only for a newly accepted document', () => {
    const src = read('app/api/documents/upload/route.ts');
    expect(src).toContain("from '@/modules/mod-004-documents/infrastructure/security/document-scanner'");
    expect(src).toContain('if (createResult.isNew)');
    expect(src).toContain('await attemptDocumentScan(repo, {');
    expect(src).toContain('if (!scanner.available)');
  });

  it('download and preview gate on the scan policy before issuing a signed URL', () => {
    for (const rel of [
      'app/api/documents/[id]/download/route.ts',
      'app/api/documents/[id]/preview/route.ts',
    ]) {
      const src = read(rel);
      const gate = src.indexOf('if (!isDocumentDownloadable(document))');
      const signedUrl = src.indexOf('const signedUrl = await getFileUrl');
      expect(gate).toBeGreaterThan(-1);
      expect(signedUrl).toBeGreaterThan(gate);
    }
  });
});

// NexCargo MOD-004 - Document scanning boundary (I-8 WP-5)
//
// The governing MOD-004 requirement is that documents are scanned for malware
// before acceptance. This environment has no approved scanning provider, no
// execution environment and no credentials for one. Rather than pretending,
// this module exposes a bounded adapter whose default implementation is
// explicitly unavailable and fails closed.
//
// When a supported scanner is approved, implement `DocumentScanner` and return
// it from `getDocumentScanner()`. The rest of the upload path does not change:
// `recordScanResult()` persists CLEAN / REJECTED / ERROR and the database trust
// gate only lets CLEAN documents become downloadable/trusted.

export type DocumentScanVerdict = 'CLEAN' | 'REJECTED' | 'ERROR';

export interface DocumentScanInput {
  documentId: string;
  file: Blob;
  fileName: string;
  fileHash: string;
}

export interface DocumentScanResult {
  status: DocumentScanVerdict;
  engine: string;
  details?: Record<string, unknown>;
}

export interface DocumentScanner {
  /** Stable identifier persisted with the verdict. */
  readonly engine: string;
  /** False when no approved scanning capability is configured. */
  readonly available: boolean;
  scan(input: DocumentScanInput): Promise<DocumentScanResult>;
}

/** Signals that no scanning capability exists; callers must stay fail-closed. */
export class DocumentScanningUnavailableError extends Error {
  constructor(
    message = 'No approved document scanning provider is configured; documents remain PENDING and are not downloadable.',
  ) {
    super(message);
    this.name = 'DocumentScanningUnavailableError';
  }
}

class UnavailableDocumentScanner implements DocumentScanner {
  readonly engine = 'unavailable';
  readonly available = false;

  async scan(): Promise<DocumentScanResult> {
    throw new DocumentScanningUnavailableError();
  }
}

/**
 * Resolve the configured scanner. Returns a fail-closed adapter until an
 * approved provider is wired in; never returns a pretend-success scanner.
 */
export function getDocumentScanner(): DocumentScanner {
  return new UnavailableDocumentScanner();
}

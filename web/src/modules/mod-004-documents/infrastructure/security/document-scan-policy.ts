// NexCargo MOD-004 - Download scan policy (I-8 WP-5)
//
// A document is only available for download/preview after a CLEAN verdict.
// PENDING, REJECTED and ERROR all fail closed. Missing scan data (for example a
// pre-WP-5 row read without the column) is treated as PENDING.

import type { DocumentScanStatus } from '../../domain/types/entities';

export function isDocumentDownloadable(document: { scanStatus?: DocumentScanStatus | null }): boolean {
  return document.scanStatus === 'CLEAN';
}

export function scanStatusForPolicy(document: { scanStatus?: DocumentScanStatus | null }): DocumentScanStatus {
  return document.scanStatus ?? 'PENDING';
}

export function scanBlockMessage(status: DocumentScanStatus): string {
  switch (status) {
    case 'CLEAN':
      return 'Document is available.';
    case 'REJECTED':
      return 'Document is unavailable: the security scan rejected it.';
    case 'ERROR':
      return 'Document is unavailable: the security scan could not complete.';
    case 'PENDING':
    default:
      return 'Document is unavailable: the security scan has not completed.';
  }
}

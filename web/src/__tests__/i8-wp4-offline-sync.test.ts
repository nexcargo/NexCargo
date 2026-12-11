// NexCargo I-8 Stage D - WP-4 offline tracking/sync tests.
//
// EVIDENCE CLASS:
// - Pure validation/ordering/outbox tests are unit tests with no database.
// - Service tests use mocked Driver resolution, ownership predicate and ingestion
//   boundary. They prove ordering, staleness handling and per-item classification.
// - Migration tests are static: they read the forward-only SQL and pin the
//   idempotency, range and authorization boundaries. Live-database proof is
//   recorded in the Stage D report.

import { describe, it, expect, vi, beforeEach } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const h = vi.hoisted(() => ({
  ingestOffline: vi.fn(),
  latest: vi.fn(),
  resolveAssignment: vi.fn(),
  rpc: vi.fn(),
  DuplicateGpsEventError: class DuplicateGpsEventError extends Error {
    constructor(trackingId: string, clientEventId: string) {
      super(`duplicate ${clientEventId} for ${trackingId}`);
      this.name = 'DuplicateGpsEventError';
    }
  },
}));

vi.mock('@/lib/auth/driver-assignment', () => ({
  resolveDriverAssignment: h.resolveAssignment,
}));

vi.mock('@/lib/supabase/server', () => ({
  createClient: vi.fn(async () => ({ rpc: h.rpc })),
}));

vi.mock('@/modules/mod-003-tracking/application/services/gps-ingestion-service', () => ({
  GpsIngestionService: class {
    ingestOffline = h.ingestOffline;
  },
}));

vi.mock('@/modules/mod-003-tracking/infrastructure/repositories/gps-update-repository', () => ({
  DuplicateGpsEventError: h.DuplicateGpsEventError,
  GpsUpdateRepository: class {
    getLatestTimestamp = h.latest;
  },
}));

import {
  OfflineSyncService,
  sortOfflineItems,
  validateOfflineItem,
  type OfflineSyncItem,
} from '@/modules/mod-003-tracking/application/services/offline-sync-service';
import { DuplicateGpsEventError } from '@/modules/mod-003-tracking/infrastructure/repositories/gps-update-repository';
import { OfflineOutbox, type OutboxStorage } from '@/modules/mod-008-mobile/domain/services/offline-outbox';

const TRACKING = '11111111-1111-4111-8111-111111111111';
const EVENT_A = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const EVENT_B = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

function item(overrides: Partial<OfflineSyncItem> = {}): OfflineSyncItem {
  return {
    clientEventId: EVENT_A,
    trackingId: TRACKING,
    latitude: -25.9653,
    longitude: 32.5832,
    timestamp: '2026-12-09T10:00:00.000Z',
    ...overrides,
  };
}

function memoryStorage(): OutboxStorage & { values: Map<string, string> } {
  const values = new Map<string, string>();
  return {
    values,
    getItem: (key) => values.get(key) ?? null,
    setItem: (key, value) => { values.set(key, value); },
    removeItem: (key) => { values.delete(key); },
  };
}

beforeEach(() => {
  h.ingestOffline.mockReset();
  h.latest.mockReset();
  h.resolveAssignment.mockReset();
  h.rpc.mockReset();
  h.ingestOffline.mockResolvedValue({ createdAt: '2026-12-09T10:00:01.000Z' });
  h.latest.mockResolvedValue(null);
  h.resolveAssignment.mockResolvedValue({ driverId: 'driver-1', assignmentId: 'assignment-1' });
  h.rpc.mockResolvedValue({ data: true, error: null });
});

describe('I-8 WP-4 - offline item validation and ordering', () => {
  it('accepts a valid sample and rejects invalid coordinates, identity and time', () => {
    const now = new Date('2026-12-09T12:00:00.000Z');
    expect(validateOfflineItem(item(), now)).toBeNull();

    expect(validateOfflineItem(item({ clientEventId: 'not-a-uuid' }), now)?.code).toBe('INVALID_CLIENT_EVENT_ID');
    expect(validateOfflineItem(item({ latitude: 91 }), now)?.code).toBe('INVALID_LATITUDE');
    expect(validateOfflineItem(item({ longitude: -181 }), now)?.code).toBe('INVALID_LONGITUDE');
    expect(validateOfflineItem(item({ timestamp: 'not-a-date' }), now)?.code).toBe('INVALID_TIMESTAMP');
    expect(validateOfflineItem(item({ timestamp: '2027-01-01T00:00:00.000Z' }), now)?.code).toBe('TIMESTAMP_IN_FUTURE');
    expect(validateOfflineItem(item({ timestamp: '2026-01-01T00:00:00.000Z' }), now)?.code).toBe('TIMESTAMP_TOO_OLD');
  });

  it('orders by capture time and then by event id, deterministically', () => {
    const ordered = sortOfflineItems([
      item({ clientEventId: EVENT_B, timestamp: '2026-12-09T10:02:00.000Z' }),
      item({ clientEventId: EVENT_A, timestamp: '2026-12-09T10:01:00.000Z' }),
    ]);
    expect(ordered.map((entry) => entry.clientEventId)).toEqual([EVENT_A, EVENT_B]);
  });
});

describe('I-8 WP-4 - offline service applies items in capture order', () => {
  it('persists out-of-order input oldest-first and reports per-item acceptance', async () => {
    const service = new OfflineSyncService();
    const summary = await service.syncBatch('user-1', [
      item({ clientEventId: EVENT_B, timestamp: '2026-12-09T10:02:00.000Z' }),
      item({ clientEventId: EVENT_A, timestamp: '2026-12-09T10:01:00.000Z' }),
    ], new Date('2026-12-09T12:00:00.000Z'));

    expect(h.ingestOffline.mock.calls.map((call) => call[0].clientEventId)).toEqual([EVENT_A, EVENT_B]);
    expect(summary.accepted).toBe(2);
    expect(summary.results.map((result) => result.status)).toEqual(['ACCEPTED', 'ACCEPTED']);
  });

  it('stores an older sample without regressing geofence state', async () => {
    h.latest.mockResolvedValue('2026-12-09T10:05:00.000Z');
    const service = new OfflineSyncService();
    const summary = await service.syncBatch('user-1', [item()], new Date('2026-12-09T12:00:00.000Z'));

    expect(h.ingestOffline).toHaveBeenCalledTimes(1);
    expect(h.ingestOffline.mock.calls[0][1]).toEqual({ evaluateGeofences: false });
    expect(summary.results[0]).toMatchObject({ status: 'ACCEPTED', geofenceEvaluated: false });
  });

  it('classifies a replayed event as DUPLICATE', async () => {
    h.ingestOffline.mockRejectedValue(new DuplicateGpsEventError(TRACKING, EVENT_A));
    const service = new OfflineSyncService();
    const summary = await service.syncBatch('user-1', [item()], new Date('2026-12-09T12:00:00.000Z'));

    expect(summary.duplicate).toBe(1);
    expect(summary.results[0].status).toBe('DUPLICATE');
  });

  it('rejects without writing when the caller has no active assignment', async () => {
    h.resolveAssignment.mockResolvedValue(null);
    const service = new OfflineSyncService();
    const summary = await service.syncBatch('user-1', [item()], new Date('2026-12-09T12:00:00.000Z'));

    expect(h.ingestOffline).not.toHaveBeenCalled();
    expect(summary.results[0]).toMatchObject({ status: 'REJECTED', code: 'NO_ACTIVE_ASSIGNMENT' });
  });

  it('rejects when the Driver does not belong to the booking Transporter', async () => {
    h.rpc.mockResolvedValue({ data: false, error: null });
    const service = new OfflineSyncService();
    const summary = await service.syncBatch('user-1', [item()], new Date('2026-12-09T12:00:00.000Z'));

    expect(h.ingestOffline).not.toHaveBeenCalled();
    expect(summary.results[0]).toMatchObject({ status: 'REJECTED', code: 'TRANSPORTER_MISMATCH' });
  });

  it('marks an item RETRYABLE when ownership cannot be resolved', async () => {
    h.rpc.mockResolvedValue({ data: null, error: { message: 'unavailable' } });
    const service = new OfflineSyncService();
    const summary = await service.syncBatch('user-1', [item()], new Date('2026-12-09T12:00:00.000Z'));

    expect(summary.retryable).toBe(1);
    expect(summary.results[0].code).toBe('OWNERSHIP_CHECK_UNAVAILABLE');
  });
});

describe('I-8 WP-4 - durable outbox', () => {
  it('deduplicates by client event id and keeps capture order', () => {
    const storage = memoryStorage();
    const outbox = new OfflineOutbox(storage, 'test-key');
    outbox.enqueue({ clientEventId: EVENT_B, trackingId: TRACKING, latitude: 1, longitude: 2, timestamp: '2026-12-09T10:02:00.000Z' });
    outbox.enqueue({ clientEventId: EVENT_A, trackingId: TRACKING, latitude: 1, longitude: 2, timestamp: '2026-12-09T10:01:00.000Z' });
    outbox.enqueue({ clientEventId: EVENT_A, trackingId: TRACKING, latitude: 1, longitude: 2, timestamp: '2026-12-09T10:01:00.000Z' });

    expect(outbox.size()).toBe(2);
    expect(outbox.pending().map((event) => event.clientEventId)).toEqual([EVENT_A, EVENT_B]);
    expect(storage.values.get('test-key')).toContain(EVENT_A);
  });

  it('applies server verdicts and retains only retryable items', async () => {
    const outbox = new OfflineOutbox(memoryStorage(), 'test-key');
    outbox.enqueue({ clientEventId: EVENT_A, trackingId: TRACKING, latitude: 1, longitude: 2, timestamp: '2026-12-09T10:01:00.000Z' });
    outbox.enqueue({ clientEventId: EVENT_B, trackingId: TRACKING, latitude: 1, longitude: 2, timestamp: '2026-12-09T10:02:00.000Z' });

    const summary = await outbox.flush(async (events) => events.map((event) => (
      event.clientEventId === EVENT_A
        ? { clientEventId: event.clientEventId, status: 'ACCEPTED' as const }
        : { clientEventId: event.clientEventId, status: 'RETRYABLE' as const, message: 'network' }
    )));

    expect(summary.sent).toBe(2);
    expect(summary.retryable).toBe(1);
    expect(outbox.pending().map((event) => event.clientEventId)).toEqual([EVENT_B]);
  });

  it('bounds the queue and drops only terminal history first', () => {
    const outbox = new OfflineOutbox(memoryStorage(), 'test-key', { maxItems: 2 });
    outbox.enqueue({ clientEventId: EVENT_A, trackingId: TRACKING, latitude: 1, longitude: 2, timestamp: '2026-12-09T10:01:00.000Z' });
    outbox.enqueue({ clientEventId: EVENT_B, trackingId: TRACKING, latitude: 1, longitude: 2, timestamp: '2026-12-09T10:02:00.000Z' });
    outbox.markSynced(EVENT_A);
    outbox.enqueue({ clientEventId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc', trackingId: TRACKING, latitude: 1, longitude: 2, timestamp: '2026-12-09T10:03:00.000Z' });

    expect(outbox.size()).toBe(2);
    expect(outbox.all().some((event) => event.clientEventId === EVENT_B)).toBe(true);
  });
});

describe('I-8 WP-4 - migration boundaries', () => {
  const sql = [
    readFileSync(resolve(process.cwd(), 'src/infrastructure/migrations/108_i8_wp4_offline_tracking_sync.sql'), 'utf8'),
    readFileSync(resolve(process.cwd(), 'src/infrastructure/migrations/110_i8_wp4_gps_transporter_ownership.sql'), 'utf8'),
  ].join('\n');

  it('pins idempotency, event-time preservation and telemetry range checks', () => {
    expect(sql).toContain('client_event_id');
    expect(sql).toContain('uq_gps_location_updates_tracking_client_event');
    expect(sql).toContain('timestamp asc');
    expect(sql).toContain('gps_location_updates_latitude_check');
    expect(sql).toContain('gps_location_updates_longitude_check');
    expect(sql).toContain("source vocabulary: GPS / NETWORK / OFFLINE_SYNC");
  });

  it('enforces Transporter ownership with a restrictive policy and a SECDEF predicate', () => {
    expect(sql).toContain('driver_owns_tracking');
    expect(sql).toContain('as restrictive');
    expect(sql).toContain('f.ownerid = b.transporter_id');
    expect(sql).toContain('grant execute on function logistics_schema.driver_owns_tracking(uuid) to authenticated');
  });

  it('does not introduce a worker fleet, broker, scheduler or second GPS table', () => {
    const executable = sql.replace(/--.*$/gm, '').toLowerCase();
    expect(executable).not.toContain('create table');
    expect(executable).not.toContain('pg_cron');
    expect(executable).not.toContain('broker');
    expect(executable).not.toContain('worker');
  });
});

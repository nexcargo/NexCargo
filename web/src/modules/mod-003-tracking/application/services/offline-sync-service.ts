// NexCargo I-8 Stage D - WP-4 offline tracking synchronisation.
//
// MOD-008 §4.4/§5.3 require an offline queue whose ordering is preserved and whose
// conflicts are resolved by server authority. This service is the server authority
// for replayed GPS samples:
//
//   - every item is validated before persistence;
//   - items are applied in client-capture order (timestamp, then event id);
//   - the existing append-only GPS repository and geofence evaluator are reused;
//   - the driver identity, active assignment and Transporter ownership are checked
//     before any write, and the database independently enforces the same boundary;
//   - a duplicate replay is reported as DUPLICATE, never as a new sample;
//   - an out-of-order sample is stored but does not regress geofence state;
//   - failures are classified REJECTED (permanent) or RETRYABLE (transient).
//
// No second GPS pipeline, tracking state, broker or scheduler is introduced.

import { createClient } from '@/lib/supabase/server';
import { resolveDriverAssignment, type DriverAssignment } from '@/lib/auth/driver-assignment';
import { ValidationError } from '@/shared/errors/app-errors';
import { GpsIngestionService } from './gps-ingestion-service';
import {
  GpsUpdateRepository,
  DuplicateGpsEventError,
} from '../../infrastructure/repositories/gps-update-repository';

export type OfflineSyncItemStatus = 'ACCEPTED' | 'DUPLICATE' | 'REJECTED' | 'RETRYABLE';

export interface OfflineSyncItem {
  clientEventId: string;
  trackingId: string;
  latitude: number;
  longitude: number;
  /** Device capture time, ISO-8601. This is the event time, not the receipt time. */
  timestamp: string;
  speedKmh?: number;
  headingDegrees?: number;
  accuracyMeters?: number;
  batteryLevel?: number;
}

export interface OfflineSyncItemResult {
  clientEventId: string;
  trackingId: string;
  status: OfflineSyncItemStatus;
  code: string;
  message: string;
  /** True when the sample advanced (or was evaluated against) live geofences. */
  geofenceEvaluated?: boolean;
  /** Server receipt time for an accepted sample. */
  receivedAt?: string;
}

export interface OfflineSyncBatchSummary {
  accepted: number;
  duplicate: number;
  rejected: number;
  retryable: number;
  results: OfflineSyncItemResult[];
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000;
const MAX_FUTURE_SKEW_MS = 5 * 60 * 1000;

/** Validate one replayed sample. Returns null when it is acceptable. */
export function validateOfflineItem(
  item: OfflineSyncItem,
  now = new Date(),
): { code: string; message: string } | null {
  if (!UUID_RE.test(item.clientEventId ?? '')) {
    return { code: 'INVALID_CLIENT_EVENT_ID', message: 'clientEventId must be a UUID' };
  }
  if (!UUID_RE.test(item.trackingId ?? '')) {
    return { code: 'INVALID_TRACKING_ID', message: 'trackingId must be a UUID' };
  }
  if (!Number.isFinite(item.latitude) || item.latitude < -90 || item.latitude > 90) {
    return { code: 'INVALID_LATITUDE', message: 'latitude must be between -90 and 90' };
  }
  if (!Number.isFinite(item.longitude) || item.longitude < -180 || item.longitude > 180) {
    return { code: 'INVALID_LONGITUDE', message: 'longitude must be between -180 and 180' };
  }

  const captured = Date.parse(item.timestamp);
  if (!item.timestamp || Number.isNaN(captured)) {
    return { code: 'INVALID_TIMESTAMP', message: 'timestamp must be an ISO-8601 instant' };
  }
  if (captured > now.getTime() + MAX_FUTURE_SKEW_MS) {
    return { code: 'TIMESTAMP_IN_FUTURE', message: 'timestamp is beyond the accepted clock skew' };
  }
  if (captured < now.getTime() - MAX_AGE_MS) {
    return { code: 'TIMESTAMP_TOO_OLD', message: 'timestamp is outside the retention window' };
  }

  if (item.speedKmh !== undefined && (!Number.isFinite(item.speedKmh) || item.speedKmh < 0 || item.speedKmh > 250)) {
    return { code: 'INVALID_SPEED', message: 'speedKmh must be between 0 and 250' };
  }
  if (item.headingDegrees !== undefined && (!Number.isFinite(item.headingDegrees) || item.headingDegrees < 0 || item.headingDegrees > 360)) {
    return { code: 'INVALID_HEADING', message: 'headingDegrees must be between 0 and 360' };
  }
  if (item.accuracyMeters !== undefined && (!Number.isFinite(item.accuracyMeters) || item.accuracyMeters < 0)) {
    return { code: 'INVALID_ACCURACY', message: 'accuracyMeters must be zero or greater' };
  }
  if (item.batteryLevel !== undefined && (!Number.isInteger(item.batteryLevel) || item.batteryLevel < 0 || item.batteryLevel > 100)) {
    return { code: 'INVALID_BATTERY', message: 'batteryLevel must be an integer between 0 and 100' };
  }

  return null;
}

/** Deterministic capture-order sort: timestamp first, event id as the tie-break. */
export function sortOfflineItems(items: OfflineSyncItem[]): OfflineSyncItem[] {
  return [...items].sort((a, b) => {
    const delta = Date.parse(a.timestamp) - Date.parse(b.timestamp);
    if (delta !== 0) return delta;
    return a.clientEventId.localeCompare(b.clientEventId);
  });
}

export class OfflineSyncService {
  private readonly ingestion = new GpsIngestionService();
  private readonly gpsRepo = new GpsUpdateRepository();

  async syncBatch(userId: string, rawItems: unknown[], now = new Date()): Promise<OfflineSyncBatchSummary> {
    const results: Array<OfflineSyncItemResult | undefined> = new Array(rawItems.length);
    const valid: Array<{ index: number; item: OfflineSyncItem }> = [];
    const seenClientEvents = new Set<string>();

    rawItems.forEach((raw, index) => {
      const item = isOfflineSyncItem(raw) ? raw : null;
      if (!item) {
        results[index] = rejected('', '', 'INVALID_ITEM', 'Each sync item must be an object');
        return;
      }

      const problem = validateOfflineItem(item, now);
      if (problem) {
        results[index] = rejected(item.clientEventId, item.trackingId, problem.code, problem.message);
        return;
      }

      if (seenClientEvents.has(item.clientEventId)) {
        results[index] = {
          clientEventId: item.clientEventId,
          trackingId: item.trackingId,
          status: 'DUPLICATE',
          code: 'DUPLICATE_IN_BATCH',
          message: 'The same client event id appears more than once in this batch',
        };
        return;
      }

      seenClientEvents.add(item.clientEventId);
      valid.push({ index, item });
    });

    const assignmentCache = new Map<string, DriverAssignment | null>();
    const ownershipCache = new Map<string, boolean | 'ERROR'>();
    const latestTimestampCache = new Map<string, string | null>();

    for (const item of sortOfflineItems(valid.map((entry) => entry.item))) {
      const index = valid.find((entry) => entry.item.clientEventId === item.clientEventId)!.index;
      results[index] = await this.syncOne(item, userId, assignmentCache, ownershipCache, latestTimestampCache);
    }

    return summarize(results as OfflineSyncItemResult[]);
  }

  private async syncOne(
    item: OfflineSyncItem,
    userId: string,
    assignmentCache: Map<string, DriverAssignment | null>,
    ownershipCache: Map<string, boolean | 'ERROR'>,
    latestTimestampCache: Map<string, string | null>,
  ): Promise<OfflineSyncItemResult> {
    // 1. Assignment-scoped Driver identity (application half of the DB boundary).
    if (!assignmentCache.has(item.trackingId)) {
      assignmentCache.set(item.trackingId, await resolveDriverAssignment(userId, item.trackingId));
    }
    const assignment = assignmentCache.get(item.trackingId);
    if (!assignment) {
      return rejected(item.clientEventId, item.trackingId, 'NO_ACTIVE_ASSIGNMENT',
        'Driver identity requires a PLANNED/ACTIVE assignment for this tracking record');
    }

    // 2. The Driver's Transporter must own the booking (database predicate).
    if (!ownershipCache.has(item.trackingId)) {
      ownershipCache.set(item.trackingId, await this.resolveTransporterOwnership(item.trackingId));
    }
    const ownership = ownershipCache.get(item.trackingId);
    if (ownership === 'ERROR') {
      return retryable(item.clientEventId, item.trackingId, 'OWNERSHIP_CHECK_UNAVAILABLE',
        'Transporter ownership could not be resolved; retry the item');
    }
    if (!ownership) {
      return rejected(item.clientEventId, item.trackingId, 'TRANSPORTER_MISMATCH',
        'The assigned Driver does not belong to the booking Transporter');
    }

    // 3. Out-of-order samples are stored but must not regress geofence state.
    if (!latestTimestampCache.has(item.trackingId)) {
      try {
        latestTimestampCache.set(item.trackingId, await this.gpsRepo.getLatestTimestamp(item.trackingId));
      } catch {
        return retryable(item.clientEventId, item.trackingId, 'POSITION_LOOKUP_FAILED',
          'The latest known position could not be read; retry the item');
      }
    }
    const latest = latestTimestampCache.get(item.trackingId) ?? null;
    const evaluateGeofences = latest === null || Date.parse(item.timestamp) >= Date.parse(latest);

    try {
      const stored = await this.ingestion.ingestOffline(
        {
          trackingId: item.trackingId,
          latitude: item.latitude,
          longitude: item.longitude,
          timestamp: item.timestamp,
          clientEventId: item.clientEventId,
          speedKmh: item.speedKmh,
          headingDegrees: item.headingDegrees,
          accuracyMeters: item.accuracyMeters,
          batteryLevel: item.batteryLevel,
        },
        { evaluateGeofences },
      );

      if (evaluateGeofences) {
        latestTimestampCache.set(item.trackingId, item.timestamp);
      }

      return {
        clientEventId: item.clientEventId,
        trackingId: item.trackingId,
        status: 'ACCEPTED',
        code: 'ACCEPTED',
        message: evaluateGeofences
          ? 'Offline sample accepted and geofences evaluated'
          : 'Offline sample accepted without regressing geofence state',
        geofenceEvaluated: evaluateGeofences,
        receivedAt: stored.createdAt,
      };
    } catch (error) {
      return this.classifyWriteError(error, item);
    }
  }

  private async resolveTransporterOwnership(trackingId: string): Promise<boolean | 'ERROR'> {
    try {
      const supabase = await createClient();
      const { data, error } = await supabase.rpc('driver_owns_tracking', { p_tracking_id: trackingId });
      if (error) return 'ERROR';
      return data === true;
    } catch {
      return 'ERROR';
    }
  }

  private classifyWriteError(error: unknown, item: OfflineSyncItem): OfflineSyncItemResult {
    if (error instanceof DuplicateGpsEventError) {
      return {
        clientEventId: item.clientEventId,
        trackingId: item.trackingId,
        status: 'DUPLICATE',
        code: 'DUPLICATE_EVENT',
        message: 'This offline sample was already persisted; no duplicate was created',
      };
    }

    if (error instanceof ValidationError) {
      return rejected(item.clientEventId, item.trackingId, 'VALIDATION_FAILED', error.message);
    }

    if (isDatabaseError(error)) {
      if (error.code === '23514') {
        return rejected(item.clientEventId, item.trackingId, 'INVALID_RANGE', 'The sample violates a telemetry range constraint');
      }
      if (error.code === '42501') {
        return rejected(item.clientEventId, item.trackingId, 'NOT_AUTHORIZED', 'The database rejected the write for this Driver and assignment');
      }
      if (error.code === '23503') {
        return rejected(item.clientEventId, item.trackingId, 'UNKNOWN_TRACKING', 'The tracking record does not exist');
      }
    }

    return retryable(item.clientEventId, item.trackingId, 'WRITE_FAILED', 'The sample could not be persisted; retry the item');
  }
}

export function summarize(results: OfflineSyncItemResult[]): OfflineSyncBatchSummary {
  return {
    accepted: results.filter((result) => result.status === 'ACCEPTED').length,
    duplicate: results.filter((result) => result.status === 'DUPLICATE').length,
    rejected: results.filter((result) => result.status === 'REJECTED').length,
    retryable: results.filter((result) => result.status === 'RETRYABLE').length,
    results,
  };
}

function isOfflineSyncItem(value: unknown): value is OfflineSyncItem {
  if (!value || typeof value !== 'object') return false;
  const item = value as Record<string, unknown>;
  return typeof item.clientEventId === 'string'
    && typeof item.trackingId === 'string'
    && typeof item.latitude === 'number'
    && typeof item.longitude === 'number'
    && typeof item.timestamp === 'string';
}

function isDatabaseError(value: unknown): value is { code: string } {
  return typeof value === 'object' && value !== null && typeof (value as { code?: unknown }).code === 'string';
}

function rejected(clientEventId: string, trackingId: string, code: string, message: string): OfflineSyncItemResult {
  return { clientEventId, trackingId, status: 'REJECTED', code, message };
}

function retryable(clientEventId: string, trackingId: string, code: string, message: string): OfflineSyncItemResult {
  return { clientEventId, trackingId, status: 'RETRYABLE', code, message };
}

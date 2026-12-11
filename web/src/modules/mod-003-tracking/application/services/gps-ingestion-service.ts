// NexCargo MOD-003 — GPS Ingestion Service (C7-001 Phase 1)
// Owner: MOD-003 Tracking & Visibility Module
// Validates GPS coordinates using existing validation logic before persistence

import { GpsUpdateRepository } from '../../infrastructure/repositories/gps-update-repository';
import type { CreateGpsUpdateParams, GpsUpdateApiShape } from '../../infrastructure/repositories/gps-update-repository';
import { ValidationError } from '@/shared/errors/app-errors';
import { createClient } from '@/lib/supabase/server';

/**
 * Service for ingesting GPS location updates with validation.
 */
export class GpsIngestionService {
  private readonly gpsUpdateRepo = new GpsUpdateRepository();

  /**
   * Submit a GPS location update after validation.
   * 
   * Validation rules per MOD-003 §4.5/§7.4:
   * - Latitude: -90 to +90
   * - Longitude: -180 to +180
   * - Speed: 0–250 km/h (optional)
   * - Accuracy: ≥ 0 metres (optional)
   * - Battery: 0–100% (optional)
   * - Online-only in C7-001 (isOffline always FALSE)
   */
  async ingest(params: Omit<CreateGpsUpdateParams, 'source' | 'isOffline'>): Promise<void> {
    // Validate coordinates
    const validationErrors = this.validateCoordinates(params.latitude, params.longitude);
    if (validationErrors.length > 0) {
      throw new ValidationError('GPS validation failed', { errors: validationErrors });
    }

    // Insert GPS update as online source (C7-001 constraint: no offline-first)
    await this.gpsUpdateRepo.create({
      ...params,
      source: 'GPS',
      isOffline: false,
    });

    // I-8 WP-3: evaluate the persisted position against active border-post
    // geofences on the existing ingestion path. The database function owns the
    // assignment-scoped authorization, coordinate validation, transition
    // detection and duplicate suppression. The GPS update is already persisted,
    // so a geofence evaluation failure must not discard valid telemetry; it is
    // surfaced for observability while the next update re-evaluates the state.
    await this.evaluateGeofences(params.trackingId, params.latitude, params.longitude);
  }

  /**
   * I-8 WP-4: persist a replayed offline sample through the same append-only
   * repository and the same geofence evaluator as online ingestion.
   *
   * The caller owns ordering and staleness decisions: the database trigger/state
   * machine remains the authority, and a sample older than the latest persisted
   * position must not regress geofence state. That is why geofence evaluation is
   * explicitly optional here.
   */
  async ingestOffline(
    params: Omit<CreateGpsUpdateParams, 'source' | 'isOffline'> & {
      clientEventId: string;
      timestamp: string;
    },
    options: { evaluateGeofences: boolean },
  ): Promise<GpsUpdateApiShape> {
    const validationErrors = this.validateCoordinates(params.latitude, params.longitude);
    if (validationErrors.length > 0) {
      throw new ValidationError('GPS validation failed', { errors: validationErrors });
    }

    const created = await this.gpsUpdateRepo.create({
      ...params,
      source: 'OFFLINE_SYNC',
      isOffline: true,
    });

    if (options.evaluateGeofences) {
      await this.evaluateGeofences(params.trackingId, params.latitude, params.longitude);
    }

    return created;
  }

  /**
   * Run the authoritative geofence evaluation in the database.
   *
   * Deliberately best-effort after persistence: telemetry must not be lost when
   * geofence processing is temporarily unavailable. The evaluation is
   * idempotent, so a later update reconstructs the correct open/closed state.
   */
  private async evaluateGeofences(trackingId: string, latitude: number, longitude: number): Promise<void> {
    try {
      const supabase = await createClient();
      const { error } = await supabase.rpc('evaluate_geofences', {
        p_tracking_id: trackingId,
        p_latitude: latitude,
        p_longitude: longitude,
      });

      if (error) {
        throw new Error(error.message);
      }
    } catch (error) {
      console.error('[GpsIngestion] Geofence evaluation failed after GPS persisted:', error);
    }
  }

  /**
   * Get the last known location for a tracking record.
   */
  async getLastLocation(trackingId: string): Promise<{ latitude: number; longitude: number; timestamp: string } | null> {
    const lastUpdate = await this.gpsUpdateRepo.getLastForTrackingId(trackingId);
    if (!lastUpdate || !lastUpdate.latitude || !lastUpdate.longitude) {
      return null;
    }

    return {
      latitude: lastUpdate.latitude,
      longitude: lastUpdate.longitude,
      timestamp: lastUpdate.timestamp,
    };
  }

  private validateCoordinates(latitude: number, longitude: number): string[] {
    const errors: string[] = [];

    if (latitude < -90 || latitude > 90) {
      errors.push(`Latitude ${latitude} out of range (-90 to 90)`);
    }

    if (longitude < -180 || longitude > 180) {
      errors.push(`Longitude ${longitude} out of range (-180 to 180)`);
    }

    return errors;
  }
}

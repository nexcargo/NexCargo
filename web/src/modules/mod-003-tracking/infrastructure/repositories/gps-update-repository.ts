// NexCargo MOD-003 — GPS Location Update Repository (C7-001 Phase 1)
// Owner: MOD-003 Tracking & Visibility Module
// Append-only GPS telemetry per MOD-003 §4.5/§7.4

import { createClient } from '@/lib/supabase/server';

interface GpsUpdateRow {
  id: string;
  tracking_id: string;
  latitude: number | null;
  longitude: number | null;
  timestamp: string;
  speed_kmh: number | null;
  heading_degrees: number | null;
  accuracy_meters: number | null;
  source: string;
  is_offline: boolean;
  battery_level: number | null;
  client_event_id: string | null;
  created_at: string;
}

export interface GpsUpdateApiShape {
  id: string;
  trackingId: string;
  latitude: number | undefined;
  longitude: number | undefined;
  timestamp: string;
  speedKmh: number | undefined;
  headingDegrees: number | undefined;
  accuracyMeters: number | undefined;
  source: string;
  isOffline: boolean;
  batteryLevel: number | undefined;
  clientEventId: string | undefined;
  createdAt: string;
}

export interface CreateGpsUpdateParams {
  trackingId: string;
  latitude: number;
  longitude: number;
  speedKmh?: number;
  headingDegrees?: number;
  accuracyMeters?: number;
  source: string;
  isOffline?: boolean;
  batteryLevel?: number;
  /** Device capture time (event time). Defaults to server now() for online samples. */
  timestamp?: string;
  /** I-8 WP-4 device-generated identity used for idempotent offline replay. */
  clientEventId?: string;
}

/**
 * Raised when an offline replay collides with the idempotency boundary
 * (tracking_id, client_event_id). The caller classifies it as DUPLICATE rather
 * than a failure.
 */
export class DuplicateGpsEventError extends Error {
  constructor(trackingId: string, clientEventId: string) {
    super(`GPS event ${clientEventId} already exists for tracking ${trackingId}`);
    this.name = 'DuplicateGpsEventError';
  }
}

/**
 * Repository for GPS location updates persistence via Supabase.
 * All writes are INSERT-ONLY (append-only). No UPDATE/DELETE.
 */
export class GpsUpdateRepository {
  private readonly schema = 'logistics_schema';
  private readonly table = 'gps_location_updates';

  async create(params: CreateGpsUpdateParams): Promise<GpsUpdateApiShape> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .insert({
        tracking_id: params.trackingId,
        latitude: params.latitude,
        longitude: params.longitude,
        timestamp: params.timestamp ?? new Date().toISOString(),
        speed_kmh: params.speedKmh ?? null,
        heading_degrees: params.headingDegrees ?? null,
        accuracy_meters: params.accuracyMeters ?? null,
        source: params.source,
        is_offline: params.isOffline ?? false,
        battery_level: params.batteryLevel ?? null,
        client_event_id: params.clientEventId ?? null,
      })
      .select()
      .single();

    if (result.error) {
      if (result.error.code === '23505' && params.clientEventId) {
        throw new DuplicateGpsEventError(params.trackingId, params.clientEventId);
      }
      throw new Error(`Failed to create GPS update: ${result.error.message}`);
    }

    return this.toApiShape(result.data as GpsUpdateRow);
  }

  async getByClientEventId(trackingId: string, clientEventId: string): Promise<GpsUpdateApiShape | null> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .select('*')
      .eq('tracking_id', trackingId)
      .eq('client_event_id', clientEventId)
      .maybeSingle();

    if (result.error && !result.data) {
      throw new Error(`Failed to get GPS update by client event: ${result.error.message}`);
    }

    return result.data ? this.toApiShape(result.data as GpsUpdateRow) : null;
  }

  async getLatestTimestamp(trackingId: string): Promise<string | null> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .select('timestamp')
      .eq('tracking_id', trackingId)
      .order('timestamp', { ascending: false })
      .limit(1)
      .maybeSingle();

    if (result.error && !result.data) {
      throw new Error(`Failed to get latest GPS timestamp: ${result.error.message}`);
    }

    return result.data ? (result.data as { timestamp: string }).timestamp : null;
  }

  async getHistory(trackingId: string, limit = 200): Promise<GpsUpdateApiShape[]> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .select('*')
      .eq('tracking_id', trackingId)
      .order('timestamp', { ascending: true })
      .limit(limit);

    if (result.error) {
      throw new Error(`Failed to get GPS history: ${result.error.message}`);
    }

    return (result.data as GpsUpdateRow[]).map(row => this.toApiShape(row));
  }

  async getLastForTrackingId(trackingId: string): Promise<GpsUpdateApiShape | null> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .select('*')
      .eq('tracking_id', trackingId)
      .order('timestamp', { ascending: false })
      .limit(1)
      .single();

    if (result.error) {
      if (result.error.code === 'PGRST116') return null;
      throw new Error(`Failed to get last GPS update: ${result.error.message}`);
    }

    return this.toApiShape(result.data as GpsUpdateRow);
  }

  async getById(id: string): Promise<GpsUpdateApiShape | null> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .select('*')
      .eq('id', id)
      .single();

    if (result.error) {
      if (result.error.code === 'PGRST116') return null;
      throw new Error(`Failed to get GPS update: ${result.error.message}`);
    }

    return this.toApiShape(result.data as GpsUpdateRow);
  }

  private toApiShape(row: GpsUpdateRow): GpsUpdateApiShape {
    return {
      id: row.id,
      trackingId: row.tracking_id,
      latitude: row.latitude ?? undefined,
      longitude: row.longitude ?? undefined,
      timestamp: row.timestamp,
      speedKmh: row.speed_kmh ?? undefined,
      headingDegrees: row.heading_degrees ?? undefined,
      accuracyMeters: row.accuracy_meters ?? undefined,
      source: row.source,
      isOffline: row.is_offline,
      batteryLevel: row.battery_level ?? undefined,
      clientEventId: row.client_event_id ?? undefined,
      createdAt: row.created_at,
    };
  }
}

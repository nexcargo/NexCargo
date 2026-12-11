// NexCargo I-8 Stage C - WP-3 geofencing tests.
//
// EVIDENCE CLASS:
// - Service integration tests are unit tests with a mocked Supabase client. They
//   prove the existing GPS ingestion path invokes the authoritative database
//   evaluator after persistence and keeps invalid coordinates out of both paths.
// - Migration-contract tests are static: they read the forward-only SQL and pin
//   the spatial model, assignment authorization, duplicate suppression and
//   scope boundaries. They are not live-database proof; live verification is
//   recorded in the Stage C report.

import { describe, it, expect, vi, beforeEach } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { ValidationError } from '@/shared/errors/app-errors';

const h = vi.hoisted(() => {
  const rpc = vi.fn(async () => ({ data: { entered: [], exited: [] }, error: null }));
  const inserts: Array<Record<string, unknown>> = [];

  function builder() {
    let payload: Record<string, unknown> = {};
    const chain: any = {
      insert(value: Record<string, unknown>) {
        payload = value;
        inserts.push(value);
        return chain;
      },
      select() {
        return chain;
      },
      single: async () => ({
        data: {
          id: 'gps-row-1',
          created_at: '2026-01-01T00:00:00.000Z',
          timestamp: '2026-01-01T00:00:00.000Z',
          ...payload,
        },
        error: null,
      }),
    };
    return chain;
  }

  const client = {
    schema: () => ({ from: () => builder() }),
    rpc,
  };

  return {
    client,
    rpc,
    inserts,
    reset() {
      rpc.mockClear();
      inserts.length = 0;
    },
  };
});

vi.mock('@/lib/supabase/server', () => ({
  createClient: vi.fn(async () => h.client),
}));

import { GpsIngestionService } from '@/modules/mod-003-tracking/application/services/gps-ingestion-service';

beforeEach(() => {
  h.reset();
});

describe('I-8 WP-3 - GPS ingestion integrates geofence evaluation', () => {
  it('persists the GPS update before invoking evaluate_geofences with the same position', async () => {
    const service = new GpsIngestionService();

    await service.ingest({
      trackingId: '11111111-1111-1111-1111-111111111111',
      latitude: -25.9653,
      longitude: 32.5832,
      speedKmh: 60,
    });

    expect(h.inserts).toHaveLength(1);
    expect(h.inserts[0]).toMatchObject({
      tracking_id: '11111111-1111-1111-1111-111111111111',
      latitude: -25.9653,
      longitude: 32.5832,
      source: 'GPS',
      is_offline: false,
    });

    expect(h.rpc).toHaveBeenCalledTimes(1);
    expect(h.rpc).toHaveBeenCalledWith('evaluate_geofences', {
      p_tracking_id: '11111111-1111-1111-1111-111111111111',
      p_latitude: -25.9653,
      p_longitude: 32.5832,
    });
  });

  it('does not insert or evaluate invalid coordinates', async () => {
    const service = new GpsIngestionService();

    await expect(
      service.ingest({
        trackingId: '11111111-1111-1111-1111-111111111111',
        latitude: 91,
        longitude: 32.5832,
      }),
    ).rejects.toBeInstanceOf(ValidationError);

    expect(h.inserts).toHaveLength(0);
    expect(h.rpc).not.toHaveBeenCalled();
  });

  it('keeps valid telemetry when geofence evaluation is temporarily unavailable', async () => {
    h.rpc.mockResolvedValueOnce({ data: null, error: { message: 'evaluation unavailable' } } as never);
    const service = new GpsIngestionService();

    await expect(
      service.ingest({
        trackingId: '11111111-1111-1111-1111-111111111111',
        latitude: -25.9,
        longitude: 32.5,
      }),
    ).resolves.toBeUndefined();

    expect(h.inserts).toHaveLength(1);
  });
});

describe('I-8 WP-3 - migration contract (static)', () => {
  const sql = readFileSync(
    resolve(__dirname, '../infrastructure/migrations/106_i8_wp3_geofencing.sql'),
    'utf8',
  );
  // Scope assertions must inspect executable SQL, not the explanatory comments.
  const executable = sql
    .split('\n')
    .filter((line) => !line.trimStart().startsWith('--'))
    .join('\n')
    .toLowerCase();

  it('models a border-post centre plus configurable 5 km radius with PostGIS', () => {
    expect(executable).toContain('create table if not exists logistics_schema.geofences');
    expect(executable).toContain('center extensions.geometry(point, 4326) not null');
    expect(executable).toContain('radius_meters numeric(12, 2) not null default 5000');
    expect(executable).toContain('using gist (center)');
  });

  it('stores append-only crossings with an open-crossing uniqueness guard', () => {
    expect(executable).toContain('create table if not exists logistics_schema.border_crossing_events');
    expect(executable).toContain('exit_timestamp timestamptz');
    expect(executable).toContain('uq_border_crossing_open');
    expect(executable).toContain('where exit_timestamp is null');
  });

  it('evaluates inclusion with geography ST_DWithin and longitude-as-X ordering', () => {
    expect(executable).toContain('st_dwithin(g.center::geography, v_point::geography, g.radius_meters)');
    expect(executable).toContain('st_makepoint(p_longitude::double precision, p_latitude::double precision)');
    expect(executable).toContain('st_setsrid(');
    expect(executable).toContain('4326');
  });

  it('enforces the assignment-scoped Driver boundary inside the evaluator', () => {
    expect(executable).toContain('security definer');
    expect(executable).toContain("set search_path to 'pg_catalog', 'public', 'extensions'");
    expect(executable).toContain('from logistics_schema.asset_assignments aa');
    expect(executable).toContain("aa.status in ('planned', 'active')");
    expect(executable).toContain('forbidden: geofence evaluation requires an assigned driver');
    expect(executable).toContain('grant execute on function public.evaluate_geofences(uuid, numeric, numeric) to authenticated');
  });

  it('suppresses duplicates and records entry/exit milestones only on transition', () => {
    expect(executable).toContain('on conflict (tracking_id, geofence_id) where exit_timestamp is null do nothing');
    expect(executable).toContain('get diagnostics v_count = row_count');
    expect(executable).toContain("'border_checkpoint_reached'");
    expect(executable).toContain("'border_checkpoint_exited'");
    expect(executable).toContain('insert into logistics_schema.tracking_events');
  });

  it('adds RLS read boundaries and no direct write policy for border events', () => {
    expect(executable).toContain('alter table logistics_schema.geofences enable row level security');
    expect(executable).toContain('alter table logistics_schema.border_crossing_events enable row level security');
    expect(executable).toContain('driver reads assigned border events');
    expect(executable).toContain('parties read border events');
    expect(executable).not.toMatch(/on logistics_schema\.border_crossing_events\s+for (insert|update|delete)/);
  });

  it('does not implement later-package corridor, offline-sync or scheduler scope', () => {
    expect(executable).not.toContain('corridor');
    expect(executable).not.toContain('offline_sync');
    expect(executable).not.toContain('pg_cron');
    expect(executable).not.toContain('worker');
  });

  it('validates coordinates before any spatial evaluation', () => {
    expect(executable).toContain('invalid_coordinates');
    expect(executable).toContain('p_latitude < -90 or p_latitude > 90');
    expect(executable).toContain('p_longitude < -180 or p_longitude > 180');
  });
});

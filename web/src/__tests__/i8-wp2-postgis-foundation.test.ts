// NexCargo I-8 Stage B — WP-2 PostGIS foundation verification
//
// These are static migration-contract tests. The authoritative spatial evidence for
// WP-2 is the applied development schema; this suite guards the forward-only
// migration against accidental edits that would silently drop the spatial
// foundation or reintroduce out-of-scope work packages.

import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const MIGRATION = resolve(
  process.cwd(),
  'src/infrastructure/migrations/105_i8_wp2_postgis_foundation.sql',
);

function migrationSql(): string {
  return readFileSync(MIGRATION, 'utf8');
}

/** Collapse whitespace so assertions are not tied to line wrapping. */
function normalized(): string {
  return migrationSql().replace(/\s+/g, ' ').toLowerCase();
}

describe('I-8 WP-2 PostGIS migration', () => {
  it('enables PostGIS in the Supabase extensions schema', () => {
    expect(normalized()).toContain('create extension if not exists postgis with schema extensions');
  });

  it('adds a derived Point(4326) location column to gps_location_updates', () => {
    const sql = normalized();
    expect(sql).toContain('logistics_schema.gps_location_updates');
    expect(sql).toContain('location geometry(point, 4326)');
    expect(sql).toContain('generated always as');
    expect(sql).toContain('stored');
  });

  it('uses longitude as X and latitude as Y', () => {
    const sql = normalized();
    const makePoint = sql.match(/st_makepoint\(([^)]*)\)/);
    expect(makePoint).not.toBeNull();
    const args = makePoint![1].split(',').map((part) => part.trim());
    expect(args[0]).toContain('longitude');
    expect(args[1]).toContain('latitude');
    expect(sql).toContain('4326');
  });

  it('guards the derived point with valid coordinate ranges', () => {
    const sql = normalized();
    expect(sql).toMatch(/latitude between -90 and 90/);
    expect(sql).toMatch(/longitude between -180 and 180/);
  });

  it('creates a GiST index for spatial queries', () => {
    expect(normalized()).toContain('using gist (location)');
  });

  it('does not pull later I-8 work packages into WP-2', () => {
    const sql = migrationSql()
      .split(/\r?\n/)
      .filter((line) => !line.trimStart().startsWith('--'))
      .join(' ')
      .replace(/\s+/g, ' ')
      .toLowerCase();
    expect(sql).not.toContain('geofence');
    expect(sql).not.toContain('border_cross');
    expect(sql).not.toContain('mobile/sync');
    expect(sql).not.toContain('offline queue');
  });
});

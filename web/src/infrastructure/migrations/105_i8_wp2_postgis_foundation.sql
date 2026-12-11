-- NexCargo I-8 Stage B — WP-2 PostGIS foundation
-- Forward-only development migration.
--
-- Scope (authorized WP-2 only):
--   1. Enable PostGIS in the Supabase `extensions` schema.
--   2. Add the single spatial column I-8 genuinely requires now:
--      a derived Point location on logistics_schema.gps_location_updates.
--   3. Index it with GiST for spatial queries.
--
-- Deliberately NOT included (later work packages):
--   geofence tables/polygons, region/corridor geometry, border-crossing events,
--   offline sync, and any application-level spatial endpoint.
--
-- Compatibility:
--   - latitude/longitude columns and all existing columns are preserved unchanged.
--   - `location` is a STORED GENERATED column (longitude = X, latitude = Y, SRID 4326),
--     so existing rows are computed during the table rewrite and every future insert is
--     kept in sync without changing the GPS ingestion code path.
--   - Coordinates outside the valid ranges yield NULL rather than an invalid point.
--     The application already rejects such values; this is defense in depth.

create extension if not exists postgis with schema extensions;

alter table logistics_schema.gps_location_updates
  add column if not exists location geometry(Point, 4326)
  generated always as (
    case
      when latitude between -90 and 90
       and longitude between -180 and 180
      then st_setsrid(
        st_makepoint(
          longitude::double precision,
          latitude::double precision
        ),
        4326
      )
    end
  ) stored;

create index if not exists idx_gps_location_gist
  on logistics_schema.gps_location_updates
  using gist (location);

comment on column logistics_schema.gps_location_updates.location is
  'I-8 WP-2 derived PostGIS point (SRID 4326, longitude=X, latitude=Y); NULL when coordinates are out of range.';

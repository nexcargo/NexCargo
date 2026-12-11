-- NexCargo I-8 Stage D - WP-4 Offline Tracking Synchronisation
-- Forward-only development migration.
--
-- Scope (authorized WP-4 only):
--   1. Give each client-captured GPS sample a stable client identity so a retried
--      offline batch is idempotent. `client_event_id` is generated on the device and
--      is unique per tracking record. Online-only ingestion may leave it NULL; the
--      unique index is partial for exactly that reason.
--   2. Preserve the two timestamps the specification requires:
--        timestamp   - the client capture time (event time, already the column's meaning)
--        created_at  - the server receipt time (already defaults to now())
--      No additional timestamp column is introduced and no existing value is rewritten.
--   3. Enforce coordinate and telemetry ranges at the database boundary, so an
--      offline replay cannot persist a malformed sample that the application gate
--      somehow missed.
--   4. Provide an ordered read path for catch-up and diagnostics.
--
-- Deliberately NOT included: a second GPS pipeline, a duplicate tracking state, a
-- worker fleet, a message broker, a scheduler, RLS weakening or assignment bypass.
-- The existing GpsIngestionService / GpsUpdateRepository path and the existing
-- assignment-scoped INSERT policy ("Driver inserts GPS updates", migration 070)
-- remain the only write boundary. Offline replay uses the same table and the same
-- policy under the caller's session.

-- ---------------------------------------------------------------------------
-- 1. Client identity for idempotent offline replay
-- ---------------------------------------------------------------------------

alter table logistics_schema.gps_location_updates
  add column if not exists client_event_id uuid;

comment on column logistics_schema.gps_location_updates.client_event_id is
  'I-8 WP-4 device-generated event identity. Unique per tracking record; NULL for online samples without an offline identity.';

create unique index if not exists uq_gps_location_updates_tracking_client_event
  on logistics_schema.gps_location_updates (tracking_id, client_event_id)
  where client_event_id is not null;

comment on index logistics_schema.uq_gps_location_updates_tracking_client_event is
  'I-8 WP-4 idempotency boundary: one persisted sample per device event, per tracking record.';

-- Ordered catch-up read path (oldest first) and latest-position lookups.
create index if not exists idx_gps_location_updates_tracking_timestamp
  on logistics_schema.gps_location_updates (tracking_id, timestamp asc);

-- ---------------------------------------------------------------------------
-- 2. Telemetry range checks at the database boundary
-- ---------------------------------------------------------------------------

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.gps_location_updates'::regclass
      and conname = 'gps_location_updates_latitude_check'
  ) then
    alter table logistics_schema.gps_location_updates
      add constraint gps_location_updates_latitude_check
      check (latitude >= -90 and latitude <= 90);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.gps_location_updates'::regclass
      and conname = 'gps_location_updates_longitude_check'
  ) then
    alter table logistics_schema.gps_location_updates
      add constraint gps_location_updates_longitude_check
      check (longitude >= -180 and longitude <= 180);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.gps_location_updates'::regclass
      and conname = 'gps_location_updates_speed_check'
  ) then
    alter table logistics_schema.gps_location_updates
      add constraint gps_location_updates_speed_check
      check (speed_kmh is null or (speed_kmh >= 0 and speed_kmh <= 250));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.gps_location_updates'::regclass
      and conname = 'gps_location_updates_accuracy_check'
  ) then
    alter table logistics_schema.gps_location_updates
      add constraint gps_location_updates_accuracy_check
      check (accuracy_meters is null or accuracy_meters >= 0);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.gps_location_updates'::regclass
      and conname = 'gps_location_updates_heading_check'
  ) then
    alter table logistics_schema.gps_location_updates
      add constraint gps_location_updates_heading_check
      check (heading_degrees is null or (heading_degrees >= 0 and heading_degrees <= 360));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.gps_location_updates'::regclass
      and conname = 'gps_location_updates_battery_check'
  ) then
    alter table logistics_schema.gps_location_updates
      add constraint gps_location_updates_battery_check
      check (battery_level is null or (battery_level >= 0 and battery_level <= 100));
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. Offline source vocabulary
-- ---------------------------------------------------------------------------
-- `source` is an open varchar in the existing schema. MOD-003 names GPS /
-- NETWORK / OFFLINE_SYNC; this migration only documents the offline value and
-- does not constrain existing online writers.
comment on column logistics_schema.gps_location_updates.source is
  'MOD-003 §4.5 source vocabulary: GPS / NETWORK / OFFLINE_SYNC. Offline replay uses OFFLINE_SYNC and sets is_offline = true.';

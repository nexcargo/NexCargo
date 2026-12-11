-- NexCargo I-8 Stage C - WP-3 Geofencing
-- Forward-only development migration.
--
-- Scope (authorized WP-3 only):
--   1. A bounded PostGIS geofence model: a border-post centre and a configurable
--      radius (MOD-003 section 4.8, default 5 km). This is the governing border
--      detection model, not a general region/corridor polygon model.
--   2. An append-only border-crossing event log that records entry and exit
--      transitions for a tracking record and prevents duplicate open events.
--   3. A SECURITY DEFINER evaluation function invoked from the existing GPS
--      ingestion path. It enforces the same assignment-scoped Driver boundary
--      the GPS INSERT policy already uses, and records the transition in the
--      immutable tracking_events milestone log.
--
-- Deliberately NOT included (later work packages):
--   offline synchronisation, corridor/region geometry, logistics APIs,
--   worker queues or schedulers, notification delivery.
--
-- Compatibility:
--   - Additive only; no existing table, column, policy or function is modified.
--   - latitude/longitude inputs follow the established order: longitude = X,
--     latitude = Y, SRID 4326.

create table if not exists logistics_schema.geofences (
  id uuid primary key default gen_random_uuid(),
  geofence_id varchar(100) not null unique,
  name varchar(200) not null,
  border_post_id varchar(100),
  center extensions.geometry(Point, 4326) not null,
  radius_meters numeric(12, 2) not null default 5000
    check (radius_meters > 0 and radius_meters <= 100000),
  is_active boolean not null default true,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_geofences_center_gist
  on logistics_schema.geofences using gist (center);

comment on table logistics_schema.geofences is
  'I-8 WP-3 border-post geofences: centre point plus configurable radius (default 5 km) per MOD-003 4.8.';
comment on column logistics_schema.geofences.center is
  'Geofence centre (SRID 4326). Longitude is X and latitude is Y.';
comment on column logistics_schema.geofences.radius_meters is
  'Geofence radius in metres; MOD-003 section 4.8 default is 5000.';

create table if not exists logistics_schema.border_crossing_events (
  id uuid primary key default gen_random_uuid(),
  border_event_id varchar(100) not null unique,
  tracking_id uuid not null
    references logistics_schema.shipment_tracking_records(id),
  geofence_id uuid not null
    references logistics_schema.geofences(id),
  border_post_id varchar(100),
  entry_timestamp timestamptz not null default now(),
  exit_timestamp timestamptz,
  geofence_radius numeric(12, 2) not null,
  notification_sent boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- At most one open crossing per (tracking, geofence). This is the concurrency-safe
-- duplicate guard: repeated GPS updates cannot open a second event for the same
-- ongoing crossing, and a transition is recorded only when this insert succeeds.
create unique index if not exists uq_border_crossing_open
  on logistics_schema.border_crossing_events (tracking_id, geofence_id)
  where exit_timestamp is null;

create index if not exists idx_border_crossing_tracking
  on logistics_schema.border_crossing_events (tracking_id, entry_timestamp desc);

comment on table logistics_schema.border_crossing_events is
  'I-8 WP-3 append-only border crossing transitions. An open row (exit_timestamp IS NULL) represents an ongoing crossing.';

-- ---------------------------------------------------------------------------
-- RLS: geofences are readable by authenticated users but writable only by
-- ADMIN/SUPER_ADMIN. Border events are written only by the evaluation
-- function (SECURITY DEFINER); no direct INSERT/UPDATE/DELETE policy exists.
-- ---------------------------------------------------------------------------

alter table logistics_schema.geofences enable row level security;
alter table logistics_schema.border_crossing_events enable row level security;

-- RLS is only effective once the table privileges exist. Geofences are
-- admin-writable (policy-restricted); border events are read-only to clients
-- and written only by the SECURITY DEFINER evaluator.
grant select, insert, update, delete on logistics_schema.geofences to authenticated;
grant select on logistics_schema.border_crossing_events to authenticated;

drop policy if exists "Authenticated reads active geofences" on logistics_schema.geofences;
create policy "Authenticated reads active geofences"
  on logistics_schema.geofences
  for select
  to authenticated
  using (is_active = true);

drop policy if exists "Admin superadmin manage geofences" on logistics_schema.geofences;
create policy "Admin superadmin manage geofences"
  on logistics_schema.geofences
  for all
  to authenticated
  using (
    exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('ADMIN', 'SUPER_ADMIN')
    )
  )
  with check (
    exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('ADMIN', 'SUPER_ADMIN')
    )
  );

drop policy if exists "Admin superadmin read border events" on logistics_schema.border_crossing_events;
create policy "Admin superadmin read border events"
  on logistics_schema.border_crossing_events
  for select
  to authenticated
  using (
    exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
  );

drop policy if exists "Parties read border events" on logistics_schema.border_crossing_events;
create policy "Parties read border events"
  on logistics_schema.border_crossing_events
  for select
  to authenticated
  using (
    tracking_id in (
      select tr.id
      from logistics_schema.shipment_tracking_records tr
      join logistics_schema.bookings b on b.id = tr.booking_id
      where b.shipper_id = auth.uid()
         or b.transporter_id = auth.uid()
    )
  );

drop policy if exists "Driver reads assigned border events" on logistics_schema.border_crossing_events;
create policy "Driver reads assigned border events"
  on logistics_schema.border_crossing_events
  for select
  to authenticated
  using (
    exists (
      select 1
      from logistics_schema.asset_assignments aa
      join logistics_schema.drivers d on d.id = aa.driver_id
      where d.platform_user_id = auth.uid()
        and aa.shipment_tracking_id = border_crossing_events.tracking_id
        and aa.status in ('PLANNED', 'ACTIVE')
    )
  );

-- ---------------------------------------------------------------------------
-- Geofence evaluation
--
-- Called from the existing GPS ingestion service immediately after a GPS update
-- is persisted. It:
--   * validates coordinates and fails closed on invalid input;
--   * authorizes the caller as the Driver assigned to this tracking record
--     (identical to the GPS INSERT policy), unless invoked by service_role;
--   * closes open crossings whose geofence no longer contains the point;
--   * opens a crossing for each containing active geofence that has no open row;
--   * appends the corresponding BORDER_CHECKPOINT_REACHED / _EXITED milestone
--     to tracking_events only when a real transition occurred.
--
-- Repeated GPS updates inside the same geofence therefore produce no new rows.
-- ---------------------------------------------------------------------------

create or replace function public.evaluate_geofences(
  p_tracking_id uuid,
  p_latitude numeric,
  p_longitude numeric
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'extensions'
as $function$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(auth.role(), '');
  v_point extensions.geometry;
  v_assigned boolean;
  v_row record;
  v_count integer;
  v_entered jsonb := '[]'::jsonb;
  v_exited jsonb := '[]'::jsonb;
begin
  if p_tracking_id is null then
    raise exception 'INVALID_TRACKING_ID: tracking id is required';
  end if;

  if p_latitude is null or p_longitude is null
     or p_latitude < -90 or p_latitude > 90
     or p_longitude < -180 or p_longitude > 180 then
    raise exception 'INVALID_COORDINATES: latitude must be within [-90,90] and longitude within [-180,180]';
  end if;

  -- Assignment-scoped Driver boundary; service_role is the trusted maintenance path.
  if v_role <> 'service_role' then
    if v_uid is null then
      raise exception 'UNAUTHORIZED: geofence evaluation requires an authenticated Driver';
    end if;

    select exists (
      select 1
      from logistics_schema.asset_assignments aa
      join logistics_schema.drivers d on d.id = aa.driver_id
      where d.platform_user_id = v_uid
        and aa.shipment_tracking_id = p_tracking_id
        and aa.status in ('PLANNED', 'ACTIVE')
    ) into v_assigned;

    if not coalesce(v_assigned, false) then
      raise exception 'FORBIDDEN: geofence evaluation requires an assigned Driver for this tracking record';
    end if;
  end if;

  v_point := extensions.st_setsrid(
    extensions.st_makepoint(p_longitude::double precision, p_latitude::double precision),
    4326
  );

  -- 1. Exit transitions: any open crossing no longer within its radius.
  for v_row in
    select bce.id, bce.geofence_id, g.name
    from logistics_schema.border_crossing_events bce
    join logistics_schema.geofences g on g.id = bce.geofence_id
    where bce.tracking_id = p_tracking_id
      and bce.exit_timestamp is null
      and not extensions.st_dwithin(g.center::geography, v_point::geography, g.radius_meters)
  loop
    update logistics_schema.border_crossing_events
       set exit_timestamp = now(),
           updated_at = now()
     where id = v_row.id
       and exit_timestamp is null;
    get diagnostics v_count = row_count;

    if v_count > 0 then
      insert into logistics_schema.tracking_events
        (tracking_id, event_type, event_timestamp, source, metadata)
      values (
        p_tracking_id,
        'BORDER_CHECKPOINT_EXITED',
        now(),
        'GPS',
        jsonb_build_object('geofenceId', v_row.geofence_id, 'geofenceName', v_row.name, 'detection', 'GEOFENCE')
      );
      v_exited := v_exited || jsonb_build_object(
        'geofenceId', v_row.geofence_id,
        'name', v_row.name
      );
    end if;
  end loop;

  -- 2. Entry transitions: containing active geofences without an open crossing.
  for v_row in
    select g.id, g.geofence_id, g.name, g.border_post_id, g.radius_meters
    from logistics_schema.geofences g
    where g.is_active
      and extensions.st_dwithin(g.center::geography, v_point::geography, g.radius_meters)
      and not exists (
        select 1
        from logistics_schema.border_crossing_events bce
        where bce.tracking_id = p_tracking_id
          and bce.geofence_id = g.id
          and bce.exit_timestamp is null
      )
  loop
    insert into logistics_schema.border_crossing_events
      (border_event_id, tracking_id, geofence_id, border_post_id,
       entry_timestamp, geofence_radius)
    values (
      gen_random_uuid()::text,
      p_tracking_id,
      v_row.id,
      v_row.border_post_id,
      now(),
      v_row.radius_meters
    )
    on conflict (tracking_id, geofence_id) where exit_timestamp is null do nothing;
    get diagnostics v_count = row_count;

    if v_count > 0 then
      insert into logistics_schema.tracking_events
        (tracking_id, event_type, event_timestamp, source, metadata)
      values (
        p_tracking_id,
        'BORDER_CHECKPOINT_REACHED',
        now(),
        'GPS',
        jsonb_build_object('geofenceId', v_row.geofence_id, 'geofenceName', v_row.name, 'detection', 'GEOFENCE')
      );
      v_entered := v_entered || jsonb_build_object(
        'geofenceId', v_row.geofence_id,
        'name', v_row.name
      );
    end if;
  end loop;

  return jsonb_build_object('entered', v_entered, 'exited', v_exited);
end;
$function$;

revoke all on function public.evaluate_geofences(uuid, numeric, numeric) from public;
revoke all on function public.evaluate_geofences(uuid, numeric, numeric) from anon;
grant execute on function public.evaluate_geofences(uuid, numeric, numeric) to authenticated;
grant execute on function public.evaluate_geofences(uuid, numeric, numeric) to service_role;

comment on function public.evaluate_geofences(uuid, numeric, numeric) is
  'I-8 WP-3: authoritative, idempotent entry/exit determination for the existing GPS ingestion path.';

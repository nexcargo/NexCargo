-- NexCargo I-8 Stage E - WP-7 Border / Corridor Runtime
-- Forward-only development migration.
--
-- Scope (authorized WP-7 only):
--   1. Make the existing MOD-009 reference data (regions, logistics_corridors)
--      readable by authenticated sessions. The tables and policies already exist
--      (migration 014) but the table privilege was never granted, so every
--      corridor lookup failed with 42501. This adds the missing SELECT grant.
--   2. Link the canonical shipment (WP-6) to an advisory corridor assignment.
--      Assignment is user-confirmed per MOD-009 section 7.3 and never changes the
--      MOD-003 tracking lifecycle.
--   3. Extend the WP-3 border-crossing log with the MOD-009 border transition
--      attributes (validation, clearance, delay, source, regions, corridor) and
--      an append-only decision history. GPS geofence detection remains the
--      authoritative crossing detector; this migration does not fabricate events.
--   4. Add shipment-level compliance-check records. They are advisory evidence
--      only. MOD-009 section 7.1 forbids the platform from executing customs or
--      legal clearance, so a record is never an approval and never blocks a
--      shipment by itself.
--
-- Deliberately NOT included: customs clearance execution, government/OSBP
-- integration, routing optimisation, corridor geometry, geofence administration,
-- workers, schedulers or a second tracking pipeline.

-- ---------------------------------------------------------------------------
-- 1. MOD-009 reference data becomes readable through a session client
-- ---------------------------------------------------------------------------

grant select on logistics_schema.regions to authenticated;
grant select on logistics_schema.logistics_corridors to authenticated;

comment on table logistics_schema.regions is
  'MOD-009 country-level reference data. Readable by authenticated sessions; administration stays governance-owned.';
comment on table logistics_schema.logistics_corridors is
  'MOD-009 advisory corridor reference data. Readable by authenticated sessions; assignment is user-confirmed and does not optimise routing.';

-- ---------------------------------------------------------------------------
-- 2. Shipment corridor assignment projection
-- ---------------------------------------------------------------------------

alter table logistics_schema.shipments
  add column if not exists corridor_assigned_at timestamptz,
  add column if not exists corridor_assignment_method varchar(40),
  add column if not exists corridor_assigned_by uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.shipments'::regclass
      and conname = 'shipments_corridor_assignment_method_check'
  ) then
    alter table logistics_schema.shipments
      add constraint shipments_corridor_assignment_method_check
      check (
        corridor_assignment_method is null
        or corridor_assignment_method in (
          'ORIGIN_DESTINATION_MATCH', 'HISTORICAL_CORRIDOR', 'USER_CONFIRMED'
        )
      );
  end if;
end;
$$;

comment on column logistics_schema.shipments.corridor_id is
  'MOD-009 advisory corridor assignment; does not override the MOD-003 tracking state.';
comment on column logistics_schema.shipments.corridor_assignment_method is
  'MOD-009 section 7.3 assignment method; USER_CONFIRMED is the default for manual assignment.';

-- ---------------------------------------------------------------------------
-- 3. Border transition attributes on the WP-3 crossing log
-- ---------------------------------------------------------------------------

alter table logistics_schema.border_crossing_events
  add column if not exists from_region_id uuid,
  add column if not exists to_region_id uuid,
  add column if not exists corridor_id uuid,
  add column if not exists validation_status varchar(20) not null default 'PENDING',
  add column if not exists clearance_status varchar(20) not null default 'PENDING',
  add column if not exists event_source varchar(20) not null default 'GPS',
  add column if not exists delay_minutes integer not null default 0,
  add column if not exists notes text,
  add column if not exists last_recorded_by uuid,
  add column if not exists last_recorded_at timestamptz;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.border_crossing_events'::regclass
      and conname = 'border_crossing_events_from_region_id_fkey'
  ) then
    alter table logistics_schema.border_crossing_events
      add constraint border_crossing_events_from_region_id_fkey
      foreign key (from_region_id) references logistics_schema.regions(region_id)
      on delete set null;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.border_crossing_events'::regclass
      and conname = 'border_crossing_events_to_region_id_fkey'
  ) then
    alter table logistics_schema.border_crossing_events
      add constraint border_crossing_events_to_region_id_fkey
      foreign key (to_region_id) references logistics_schema.regions(region_id)
      on delete set null;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.border_crossing_events'::regclass
      and conname = 'border_crossing_events_corridor_id_fkey'
  ) then
    alter table logistics_schema.border_crossing_events
      add constraint border_crossing_events_corridor_id_fkey
      foreign key (corridor_id) references logistics_schema.logistics_corridors(corridor_id)
      on delete set null;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.border_crossing_events'::regclass
      and conname = 'border_crossing_events_validation_status_check'
  ) then
    alter table logistics_schema.border_crossing_events
      add constraint border_crossing_events_validation_status_check
      check (validation_status in ('PENDING', 'VALIDATED', 'COMPLETED', 'DELAYED'));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.border_crossing_events'::regclass
      and conname = 'border_crossing_events_clearance_status_check'
  ) then
    alter table logistics_schema.border_crossing_events
      add constraint border_crossing_events_clearance_status_check
      check (clearance_status in ('PENDING', 'PRE_CLEARED', 'CLEARED', 'HELD'));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.border_crossing_events'::regclass
      and conname = 'border_crossing_events_event_source_check'
  ) then
    alter table logistics_schema.border_crossing_events
      add constraint border_crossing_events_event_source_check
      check (event_source in ('GPS', 'MANUAL', 'OSBP_INTEGRATION'));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.border_crossing_events'::regclass
      and conname = 'border_crossing_events_delay_minutes_check'
  ) then
    alter table logistics_schema.border_crossing_events
      add constraint border_crossing_events_delay_minutes_check
      check (delay_minutes >= 0);
  end if;
end;
$$;

comment on column logistics_schema.border_crossing_events.validation_status is
  'MOD-009 section 4.4 operational observation. It is not a customs or legal determination.';
comment on column logistics_schema.border_crossing_events.clearance_status is
  'MOD-009 section 4.4 recorded observation. The platform never executes customs clearance.';
comment on column logistics_schema.border_crossing_events.event_source is
  'GPS = geofence detection; MANUAL = an authorized operator recorded the transition; OSBP_INTEGRATION is reserved for an approved external connector.';

create index if not exists idx_border_crossing_corridor
  on logistics_schema.border_crossing_events (corridor_id, entry_timestamp desc);
create index if not exists idx_border_crossing_status
  on logistics_schema.border_crossing_events (validation_status, clearance_status);

-- Derive corridor context and the shipment border flag from the shipment that
-- owns the tracking record. Regions are deliberately not inferred: a corridor
-- is an advisory route, not proof of which two jurisdictions were crossed.
create or replace function logistics_schema.set_border_event_context()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
begin
  if new.event_source is null then
    new.event_source := 'GPS';
  end if;

  if new.corridor_id is null then
    select s.corridor_id
      into new.corridor_id
      from logistics_schema.shipments s
     where s.shipment_tracking_id = new.tracking_id
       and s.is_deleted = false
     limit 1;
  end if;

  update logistics_schema.shipments
     set border_crossing = true,
         updated_at = now()
   where shipment_tracking_id = new.tracking_id
     and is_deleted = false;

  return new;
end;
$function$;

drop trigger if exists trg_border_event_context on logistics_schema.border_crossing_events;
create trigger trg_border_event_context
  before insert on logistics_schema.border_crossing_events
  for each row
  execute function logistics_schema.set_border_event_context();

-- Append-only decision history. The trigger records every operational status
-- change so the border log remains auditable without rewriting the transition.
create table if not exists logistics_schema.border_transition_decisions (
  id uuid primary key default gen_random_uuid(),
  border_event_id uuid not null
    references logistics_schema.border_crossing_events(id) on delete cascade,
  tracking_id uuid not null
    references logistics_schema.shipment_tracking_records(id) on delete cascade,
  field_name varchar(50) not null,
  old_value text,
  new_value text,
  actor_id uuid,
  reason text,
  recorded_at timestamptz not null default now()
);

create index if not exists idx_border_decisions_event
  on logistics_schema.border_transition_decisions (border_event_id, recorded_at desc);

comment on table logistics_schema.border_transition_decisions is
  'I-8 WP-7 append-only audit of border transition validation, clearance and delay observations.';

create or replace function logistics_schema.log_border_event_decision()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_actor uuid := auth.uid();
  v_reason text := coalesce(new.notes, old.notes);
begin
  if new.validation_status is distinct from old.validation_status then
    insert into logistics_schema.border_transition_decisions
      (border_event_id, tracking_id, field_name, old_value, new_value, actor_id, reason)
    values (new.id, new.tracking_id, 'validation_status', old.validation_status,
            new.validation_status, v_actor, v_reason);
  end if;

  if new.clearance_status is distinct from old.clearance_status then
    insert into logistics_schema.border_transition_decisions
      (border_event_id, tracking_id, field_name, old_value, new_value, actor_id, reason)
    values (new.id, new.tracking_id, 'clearance_status', old.clearance_status,
            new.clearance_status, v_actor, v_reason);
  end if;

  if new.delay_minutes is distinct from old.delay_minutes then
    insert into logistics_schema.border_transition_decisions
      (border_event_id, tracking_id, field_name, old_value, new_value, actor_id, reason)
    values (new.id, new.tracking_id, 'delay_minutes', old.delay_minutes::text,
            new.delay_minutes::text, v_actor, v_reason);
  end if;

  if new.from_region_id is distinct from old.from_region_id then
    insert into logistics_schema.border_transition_decisions
      (border_event_id, tracking_id, field_name, old_value, new_value, actor_id, reason)
    values (new.id, new.tracking_id, 'from_region_id', old.from_region_id::text,
            new.from_region_id::text, v_actor, v_reason);
  end if;

  if new.to_region_id is distinct from old.to_region_id then
    insert into logistics_schema.border_transition_decisions
      (border_event_id, tracking_id, field_name, old_value, new_value, actor_id, reason)
    values (new.id, new.tracking_id, 'to_region_id', old.to_region_id::text,
            new.to_region_id::text, v_actor, v_reason);
  end if;

  if new.corridor_id is distinct from old.corridor_id then
    insert into logistics_schema.border_transition_decisions
      (border_event_id, tracking_id, field_name, old_value, new_value, actor_id, reason)
    values (new.id, new.tracking_id, 'corridor_id', old.corridor_id::text,
            new.corridor_id::text, v_actor, v_reason);
  end if;

  return new;
end;
$function$;

drop trigger if exists trg_border_event_decision on logistics_schema.border_crossing_events;
create trigger trg_border_event_decision
  after update on logistics_schema.border_crossing_events
  for each row
  execute function logistics_schema.log_border_event_decision();

-- ---------------------------------------------------------------------------
-- 4. Shipment-level compliance checks (advisory evidence only)
-- ---------------------------------------------------------------------------

create table if not exists logistics_schema.shipment_compliance_checks (
  id uuid primary key default gen_random_uuid(),
  compliance_check_id varchar(80) not null unique,
  shipment_id uuid not null
    references logistics_schema.shipments(id) on delete cascade,
  tracking_id uuid
    references logistics_schema.shipment_tracking_records(id) on delete set null,
  checkpoint_type varchar(40) not null,
  status varchar(20) not null default 'PENDING',
  required_documents text[] not null default '{}',
  findings jsonb not null default '{}'::jsonb,
  notes text,
  checked_by uuid,
  checked_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.shipment_compliance_checks'::regclass
      and conname = 'shipment_compliance_checks_type_check'
  ) then
    alter table logistics_schema.shipment_compliance_checks
      add constraint shipment_compliance_checks_type_check
      check (checkpoint_type in (
        'CUSTOMS_DOCUMENTATION', 'VEHICLE_LICENSING', 'DRIVER_AUTHORIZATION',
        'CARGO_RESTRICTION', 'INSURANCE_VERIFICATION'
      ));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.shipment_compliance_checks'::regclass
      and conname = 'shipment_compliance_checks_status_check'
  ) then
    alter table logistics_schema.shipment_compliance_checks
      add constraint shipment_compliance_checks_status_check
      check (status in ('PENDING', 'PASSED', 'FAILED', 'FLAGGED'));
  end if;
end;
$$;

create index if not exists idx_shipment_compliance_shipment
  on logistics_schema.shipment_compliance_checks (shipment_id, checked_at desc);

comment on table logistics_schema.shipment_compliance_checks is
  'I-8 WP-7 advisory compliance evidence. A PASSED row is a recorded observation, not customs clearance or legal approval.';

-- ---------------------------------------------------------------------------
-- 5. RLS and privileges
-- ---------------------------------------------------------------------------

alter table logistics_schema.border_transition_decisions enable row level security;
alter table logistics_schema.shipment_compliance_checks enable row level security;

grant select on logistics_schema.border_transition_decisions to authenticated;
grant select on logistics_schema.shipment_compliance_checks to authenticated;

drop policy if exists "Border decisions party read" on logistics_schema.border_transition_decisions;
create policy "Border decisions party read"
  on logistics_schema.border_transition_decisions
  for select
  to authenticated
  using (
    border_event_id in (
      select bce.id
      from logistics_schema.border_crossing_events bce
      join logistics_schema.shipment_tracking_records tr on tr.id = bce.tracking_id
      join logistics_schema.bookings b on b.id = tr.booking_id
      where b.shipper_id = auth.uid() or b.transporter_id = auth.uid()
    )
    or exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
    or exists (
      select 1
      from logistics_schema.asset_assignments aa
      join logistics_schema.drivers d on d.id = aa.driver_id
      where d.platform_user_id = auth.uid()
        and aa.shipment_tracking_id = border_transition_decisions.tracking_id
        and aa.status in ('PLANNED', 'ACTIVE')
    )
  );

drop policy if exists "Shipment compliance party read" on logistics_schema.shipment_compliance_checks;
create policy "Shipment compliance party read"
  on logistics_schema.shipment_compliance_checks
  for select
  to authenticated
  using (
    shipment_id in (
      select s.id from logistics_schema.shipments s
      where s.shipper_id = auth.uid() or s.transporter_id = auth.uid()
    )
    or exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
    or (
      has_operational_scope('operational_read')
      and exists (
        select 1 from logistics_schema.shipments s
        where s.id = shipment_compliance_checks.shipment_id
          and s.transporter_id = logistics_schema.delegated_principal()
      )
    )
  );

-- ---------------------------------------------------------------------------
-- 6. Authorized operational functions
-- ---------------------------------------------------------------------------

create or replace function public.assign_shipment_corridor(
  p_shipment_id uuid,
  p_corridor_id uuid,
  p_method text default 'USER_CONFIRMED'
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(auth.role(), '');
  v_shipment logistics_schema.shipments%rowtype;
  v_corridor logistics_schema.logistics_corridors%rowtype;
  v_method text := coalesce(nullif(p_method, ''), 'USER_CONFIRMED');
begin
  if p_shipment_id is null or p_corridor_id is null then
    raise exception 'INVALID_ARGUMENT: shipment and corridor are required';
  end if;

  if v_method not in ('ORIGIN_DESTINATION_MATCH', 'HISTORICAL_CORRIDOR', 'USER_CONFIRMED') then
    raise exception 'INVALID_METHOD: unsupported corridor assignment method';
  end if;

  select * into v_shipment
  from logistics_schema.shipments
  where id = p_shipment_id and is_deleted = false;

  if not found then
    raise exception 'SHIPMENT_NOT_FOUND';
  end if;

  if v_role <> 'service_role' then
    if v_uid is null then
      raise exception 'UNAUTHORIZED: authentication required';
    end if;
    if v_uid not in (v_shipment.shipper_id, v_shipment.transporter_id)
       and not exists (
         select 1 from app.platform_roles pr
         where pr.user_id = v_uid
           and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
       ) then
      raise exception 'FORBIDDEN: only a shipment party or governance may assign a corridor';
    end if;
  end if;

  select * into v_corridor
  from logistics_schema.logistics_corridors
  where corridor_id = p_corridor_id and active_status = true;

  if not found then
    raise exception 'CORRIDOR_NOT_FOUND_OR_INACTIVE';
  end if;

  update logistics_schema.shipments
     set corridor_id = v_corridor.corridor_id,
         corridor_assigned_at = now(),
         corridor_assignment_method = v_method,
         corridor_assigned_by = v_uid,
         updated_at = now()
   where id = v_shipment.id;

  if v_shipment.shipment_tracking_id is not null then
    insert into logistics_schema.tracking_events
      (tracking_id, event_type, event_timestamp, source, metadata)
    values (
      v_shipment.shipment_tracking_id,
      'CORRIDOR_ASSIGNED',
      now(),
      'SYSTEM',
      jsonb_build_object(
        'corridorId', v_corridor.corridor_id,
        'corridorCode', v_corridor.code,
        'method', v_method
      )
    );
  end if;

  return jsonb_build_object(
    'shipmentId', v_shipment.id,
    'corridorId', v_corridor.corridor_id,
    'corridorCode', v_corridor.code,
    'method', v_method,
    'assignedAt', now()
  );
end;
$function$;

create or replace function public.record_border_transition_status(
  p_border_event_id uuid,
  p_validation_status text default null,
  p_clearance_status text default null,
  p_delay_minutes integer default null,
  p_from_region_id uuid default null,
  p_to_region_id uuid default null,
  p_notes text default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(auth.role(), '');
  v_event logistics_schema.border_crossing_events%rowtype;
  v_booking_id uuid;
  v_transporter uuid;
  v_allowed boolean := false;
begin
  if p_border_event_id is null then
    raise exception 'INVALID_ARGUMENT: border event is required';
  end if;

  select * into v_event
  from logistics_schema.border_crossing_events
  where id = p_border_event_id;

  if not found then
    raise exception 'BORDER_EVENT_NOT_FOUND';
  end if;

  select b.id, b.transporter_id into v_booking_id, v_transporter
  from logistics_schema.shipment_tracking_records tr
  join logistics_schema.bookings b on b.id = tr.booking_id
  where tr.id = v_event.tracking_id;

  if v_role = 'service_role' then
    v_allowed := true;
  elsif v_uid is null then
    raise exception 'UNAUTHORIZED: authentication required';
  else
    v_allowed := (
      v_uid = v_transporter
      or exists (
        select 1 from app.platform_roles pr
        where pr.user_id = v_uid
          and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
      )
      or exists (
        select 1
        from logistics_schema.asset_assignments aa
        join logistics_schema.drivers d on d.id = aa.driver_id
        where d.platform_user_id = v_uid
          and aa.shipment_tracking_id = v_event.tracking_id
          and aa.status in ('PLANNED', 'ACTIVE')
      )
    );
  end if;

  if not v_allowed then
    raise exception 'FORBIDDEN: only the assigned Driver, booking Transporter or governance may record a border status';
  end if;

  if p_validation_status is not null
     and p_validation_status not in ('PENDING', 'VALIDATED', 'COMPLETED', 'DELAYED') then
    raise exception 'INVALID_VALIDATION_STATUS';
  end if;

  if p_clearance_status is not null
     and p_clearance_status not in ('PENDING', 'PRE_CLEARED', 'CLEARED', 'HELD') then
    raise exception 'INVALID_CLEARANCE_STATUS';
  end if;

  if p_delay_minutes is not null and p_delay_minutes < 0 then
    raise exception 'INVALID_DELAY_MINUTES';
  end if;

  update logistics_schema.border_crossing_events
     set validation_status = coalesce(p_validation_status, validation_status),
         clearance_status = coalesce(p_clearance_status, clearance_status),
         delay_minutes = coalesce(p_delay_minutes, delay_minutes),
         from_region_id = coalesce(p_from_region_id, from_region_id),
         to_region_id = coalesce(p_to_region_id, to_region_id),
         notes = coalesce(p_notes, notes),
         last_recorded_by = v_uid,
         last_recorded_at = now(),
         updated_at = now()
   where id = v_event.id;

  insert into logistics_schema.tracking_events
    (tracking_id, event_type, event_timestamp, source, metadata)
  values (
    v_event.tracking_id,
    'BORDER_TRANSITION_RECORDED',
    now(),
    'SYSTEM',
    jsonb_build_object(
      'borderEventId', v_event.border_event_id,
      'borderPostId', v_event.border_post_id,
      'validationStatus', coalesce(p_validation_status, v_event.validation_status),
      'clearanceStatus', coalesce(p_clearance_status, v_event.clearance_status),
      'delayMinutes', coalesce(p_delay_minutes, v_event.delay_minutes),
      'advisory', true
    )
  );

  return jsonb_build_object(
    'borderEventId', v_event.border_event_id,
    'id', v_event.id,
    'validationStatus', coalesce(p_validation_status, v_event.validation_status),
    'clearanceStatus', coalesce(p_clearance_status, v_event.clearance_status),
    'delayMinutes', coalesce(p_delay_minutes, v_event.delay_minutes),
    'advisory', true
  );
end;
$function$;

create or replace function public.record_shipment_compliance_check(
  p_shipment_id uuid,
  p_checkpoint_type text,
  p_status text,
  p_required_documents text[] default '{}',
  p_findings jsonb default '{}'::jsonb,
  p_notes text default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(auth.role(), '');
  v_shipment logistics_schema.shipments%rowtype;
  v_check_id varchar(80);
  v_id uuid;
begin
  if p_shipment_id is null or p_checkpoint_type is null or p_status is null then
    raise exception 'INVALID_ARGUMENT: shipment, checkpoint type and status are required';
  end if;

  if p_checkpoint_type not in (
    'CUSTOMS_DOCUMENTATION', 'VEHICLE_LICENSING', 'DRIVER_AUTHORIZATION',
    'CARGO_RESTRICTION', 'INSURANCE_VERIFICATION'
  ) then
    raise exception 'INVALID_CHECKPOINT_TYPE';
  end if;

  if p_status not in ('PENDING', 'PASSED', 'FAILED', 'FLAGGED') then
    raise exception 'INVALID_COMPLIANCE_STATUS';
  end if;

  select * into v_shipment
  from logistics_schema.shipments
  where id = p_shipment_id and is_deleted = false;

  if not found then
    raise exception 'SHIPMENT_NOT_FOUND';
  end if;

  if v_role <> 'service_role' then
    if v_uid is null then
      raise exception 'UNAUTHORIZED: authentication required';
    end if;
    if not exists (
      select 1 from app.platform_roles pr
      where pr.user_id = v_uid
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    ) then
      raise exception 'FORBIDDEN: compliance checks are recorded by governance';
    end if;
  end if;

  v_check_id := 'CMP-' || replace(gen_random_uuid()::text, '-', '');

  insert into logistics_schema.shipment_compliance_checks
    (compliance_check_id, shipment_id, tracking_id, checkpoint_type, status,
     required_documents, findings, notes, checked_by, checked_at)
  values (
    v_check_id, v_shipment.id, v_shipment.shipment_tracking_id, p_checkpoint_type, p_status,
    coalesce(p_required_documents, '{}'), coalesce(p_findings, '{}'::jsonb),
    p_notes, v_uid, now()
  )
  returning id into v_id;

  if v_shipment.shipment_tracking_id is not null then
    insert into logistics_schema.tracking_events
      (tracking_id, event_type, event_timestamp, source, metadata)
    values (
      v_shipment.shipment_tracking_id,
      'COMPLIANCE_CHECK_RECORDED',
      now(),
      'SYSTEM',
      jsonb_build_object(
        'complianceCheckId', v_check_id,
        'checkpointType', p_checkpoint_type,
        'status', p_status,
        'advisory', true
      )
    );
  end if;

  return jsonb_build_object(
    'id', v_id,
    'complianceCheckId', v_check_id,
    'shipmentId', v_shipment.id,
    'checkpointType', p_checkpoint_type,
    'status', p_status,
    'advisory', true
  );
end;
$function$;

revoke all on function public.assign_shipment_corridor(uuid, uuid, text) from public;
revoke all on function public.record_border_transition_status(uuid, text, text, integer, uuid, uuid, text) from public;
revoke all on function public.record_shipment_compliance_check(uuid, text, text, text[], jsonb, text) from public;
grant execute on function public.assign_shipment_corridor(uuid, uuid, text) to authenticated;
grant execute on function public.record_border_transition_status(uuid, text, text, integer, uuid, uuid, text) to authenticated;
grant execute on function public.record_shipment_compliance_check(uuid, text, text, text[], jsonb, text) to authenticated;
grant execute on function public.assign_shipment_corridor(uuid, uuid, text) to service_role;
grant execute on function public.record_border_transition_status(uuid, text, text, integer, uuid, uuid, text) to service_role;
grant execute on function public.record_shipment_compliance_check(uuid, text, text, text[], jsonb, text) to service_role;

comment on function public.assign_shipment_corridor(uuid, uuid, text) is
  'I-8 WP-7 advisory corridor assignment. User-confirmed per MOD-009 section 7.3; never changes tracking state.';
comment on function public.record_border_transition_status(uuid, text, text, integer, uuid, uuid, text) is
  'I-8 WP-7 records an observed border transition status. It does not execute customs clearance or legal validation.';
comment on function public.record_shipment_compliance_check(uuid, text, text, text[], jsonb, text) is
  'I-8 WP-7 advisory compliance evidence. It never blocks a shipment or certifies legal clearance.';

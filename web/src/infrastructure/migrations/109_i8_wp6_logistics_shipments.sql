-- NexCargo I-8 Stage D - WP-6 Logistics Operations / Shipments
-- Forward-only development migration.
--
-- Scope (authorized WP-6 only):
--   1. Make the existing (and previously unused) logistics_schema.shipments row the
--      single canonical logistics record for one confirmed commercial transaction.
--      It is linked 1:1 to the authoritative operational tracking record and to the
--      booking/contract that produced it.
--   2. Keep MOD-003's tracking state machine as the sole lifecycle authority. The
--      shipments row is materialised from shipment_tracking_records by trigger, so no
--      second state machine, delivery state or tracking state is introduced.
--   3. Enforce one shipment per booking, per contract and per tracking record at the
--      database boundary (partial unique indexes, so legacy/unlinked rows stay
--      possible only where they are genuinely unlinked).
--   4. Add party visibility and Transporter ownership RLS for SELECT, plus the
--      table privileges the session client needs. Writes remain trigger/system-owned.
--   5. Backfill any already-confirmed tracking record so the API is immediately
--      consistent with existing accepted Stage A/C data.
--
-- Deliberately NOT included: recurring contracts, negotiation/amendments,
-- border/corridor processing, geofence administration, a generic workflow
-- framework, financial or governance privilege exposure.

-- ---------------------------------------------------------------------------
-- 1. Linkage columns
-- ---------------------------------------------------------------------------

alter table logistics_schema.shipments
  add column if not exists booking_id uuid,
  add column if not exists shipment_tracking_id uuid,
  add column if not exists shipper_id uuid,
  add column if not exists transporter_id uuid,
  add column if not exists completed_at timestamptz;

comment on column logistics_schema.shipments.booking_id is
  'I-8 WP-6 the confirmed booking this shipment fulfils. One shipment per booking.';
comment on column logistics_schema.shipments.shipment_tracking_id is
  'I-8 WP-6 the authoritative MOD-003 tracking record. One shipment per tracking record.';
comment on column logistics_schema.shipments.shipper_id is
  'I-8 WP-6 shipper party, copied from the booking for party-scoped RLS.';
comment on column logistics_schema.shipments.transporter_id is
  'I-8 WP-6 transporter party, copied from the booking for ownership-scoped RLS.';

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.shipments'::regclass
      and conname = 'shipments_booking_id_fkey'
  ) then
    alter table logistics_schema.shipments
      add constraint shipments_booking_id_fkey
      foreign key (booking_id) references logistics_schema.bookings(id)
      on delete set null;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.shipments'::regclass
      and conname = 'shipments_shipment_tracking_id_fkey'
  ) then
    alter table logistics_schema.shipments
      add constraint shipments_shipment_tracking_id_fkey
      foreign key (shipment_tracking_id) references logistics_schema.shipment_tracking_records(id)
      on delete set null;
  end if;

  -- The legacy contract_id column existed without an FK. Add it once.
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.shipments'::regclass
      and conname = 'shipments_contract_id_fkey'
  ) then
    alter table logistics_schema.shipments
      add constraint shipments_contract_id_fkey
      foreign key (contract_id) references logistics_schema.contracts(id)
      on delete set null;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.shipments'::regclass
      and conname = 'shipments_status_check'
  ) then
    alter table logistics_schema.shipments
      add constraint shipments_status_check
      check (status in (
        'CREATED', 'BOOKED', 'AWAITING_PICKUP', 'PICKUP_ACKNOWLEDGED',
        'IN_TRANSIT', 'AT_BORDER', 'DELAYED', 'DELIVERED', 'COMPLETED', 'CANCELLED'
      ));
  end if;
end;
$$;

create unique index if not exists uq_shipments_booking
  on logistics_schema.shipments (booking_id)
  where booking_id is not null;

create unique index if not exists uq_shipments_contract
  on logistics_schema.shipments (contract_id)
  where contract_id is not null;

create unique index if not exists uq_shipments_tracking
  on logistics_schema.shipments (shipment_tracking_id)
  where shipment_tracking_id is not null;

comment on index logistics_schema.uq_shipments_booking is
  'I-8 WP-6 one canonical shipment per confirmed booking.';
comment on index logistics_schema.uq_shipments_contract is
  'I-8 WP-6 one canonical shipment per contract.';
comment on index logistics_schema.uq_shipments_tracking is
  'I-8 WP-6 one canonical shipment per authoritative tracking record.';

create index if not exists idx_shipments_transporter
  on logistics_schema.shipments (transporter_id, created_at desc);
create index if not exists idx_shipments_shipper
  on logistics_schema.shipments (shipper_id, created_at desc);

-- ---------------------------------------------------------------------------
-- 2. Materialise and keep the canonical shipment in step with MOD-003
-- ---------------------------------------------------------------------------

create or replace function logistics_schema.create_shipment_from_tracking()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_booking logistics_schema.bookings%rowtype;
begin
  select * into v_booking
  from logistics_schema.bookings
  where id = new.booking_id;

  if not found then
    -- A tracking record without a booking is not a confirmed commercial
    -- transaction; no shipment is fabricated for it.
    return new;
  end if;

  insert into logistics_schema.shipments (
    contract_id,
    booking_id,
    shipment_tracking_id,
    shipper_id,
    transporter_id,
    status,
    pickup_location,
    delivery_location,
    estimated_arrival,
    created_by,
    correlation_id,
    created_at,
    updated_at
  ) values (
    new.contract_id,
    new.booking_id,
    new.id,
    v_booking.shipper_id,
    v_booking.transporter_id,
    new.status,
    coalesce(v_booking.origin_address, ''),
    coalesce(v_booking.destination_address, ''),
    nullif(v_booking.availability_window_end, '')::timestamptz,
    v_booking.shipper_id,
    new.correlation_id,
    now(),
    now()
  )
  on conflict (shipment_tracking_id) where shipment_tracking_id is not null do nothing;

  return new;
end;
$function$;

drop trigger if exists trg_shipment_from_tracking on logistics_schema.shipment_tracking_records;
create trigger trg_shipment_from_tracking
  after insert on logistics_schema.shipment_tracking_records
  for each row
  execute function logistics_schema.create_shipment_from_tracking();

create or replace function logistics_schema.sync_shipment_from_tracking()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
begin
  update logistics_schema.shipments
     set status = new.status,
         actual_arrival = case
           when new.status in ('DELIVERED', 'COMPLETED')
             then coalesce(actual_arrival, now())
           else actual_arrival
         end,
         completed_at = case
           when new.status = 'COMPLETED' then coalesce(completed_at, now())
           else completed_at
         end,
         updated_at = now()
   where shipment_tracking_id = new.id;

  return new;
end;
$function$;

drop trigger if exists trg_shipment_sync_status on logistics_schema.shipment_tracking_records;
create trigger trg_shipment_sync_status
  after update of status on logistics_schema.shipment_tracking_records
  for each row
  when (old.status is distinct from new.status)
  execute function logistics_schema.sync_shipment_from_tracking();

-- ---------------------------------------------------------------------------
-- 3. Backfill currently confirmed tracking records
-- ---------------------------------------------------------------------------

insert into logistics_schema.shipments (
  contract_id,
  booking_id,
  shipment_tracking_id,
  shipper_id,
  transporter_id,
  status,
  pickup_location,
  delivery_location,
  estimated_arrival,
  created_by,
  correlation_id,
  created_at,
  updated_at
)
select
  tr.contract_id,
  tr.booking_id,
  tr.id,
  b.shipper_id,
  b.transporter_id,
  tr.status,
  coalesce(b.origin_address, ''),
  coalesce(b.destination_address, ''),
  nullif(b.availability_window_end, '')::timestamptz,
  b.shipper_id,
  tr.correlation_id,
  now(),
  now()
from logistics_schema.shipment_tracking_records tr
join logistics_schema.bookings b on b.id = tr.booking_id
where tr.is_deleted = false
on conflict (shipment_tracking_id) where shipment_tracking_id is not null do nothing;

-- ---------------------------------------------------------------------------
-- 4. Party visibility and Transporter ownership
-- ---------------------------------------------------------------------------

alter table logistics_schema.shipments enable row level security;

grant select on logistics_schema.shipments to authenticated;
grant select, insert, update, delete on logistics_schema.shipments to service_role;

drop policy if exists "Shipments shipper read" on logistics_schema.shipments;
create policy "Shipments shipper read"
  on logistics_schema.shipments
  for select
  to authenticated
  using (shipper_id = auth.uid());

drop policy if exists "Shipments transporter read" on logistics_schema.shipments;
create policy "Shipments transporter read"
  on logistics_schema.shipments
  for select
  to authenticated
  using (transporter_id = auth.uid());

drop policy if exists "Shipments governance read" on logistics_schema.shipments;
create policy "Shipments governance read"
  on logistics_schema.shipments
  for select
  to authenticated
  using (
    exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
  );

drop policy if exists "Shipments delegated operational read" on logistics_schema.shipments;
create policy "Shipments delegated operational read"
  on logistics_schema.shipments
  for select
  to authenticated
  using (
    has_operational_scope('operational_read')
    and transporter_id = logistics_schema.delegated_principal()
  );

comment on table logistics_schema.shipments is
  'I-8 WP-6 canonical logistics operations record. Linked 1:1 to a confirmed booking and its authoritative MOD-003 tracking record; status is materialised from the MOD-003 state machine.';

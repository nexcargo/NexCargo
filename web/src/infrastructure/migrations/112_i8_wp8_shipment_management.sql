-- NexCargo I-8 Stage E - WP-8 Remaining Shipment Management
-- Forward-only development migration.
--
-- Scope (authorized WP-8 only):
--   1. Contract amendment persistence with explicit party proposal, counterparty
--      approval, version linkage and an immutable amendment record. Signed terms
--      in logistics_schema.contracts are never overwritten; the amendment is the
--      authoritative delta and the contract version advances on approval.
--   2. Recurring-contract schedules that generate child marketplace listings per
--      period. Generation is idempotent per (schedule, period), inherits the
--      parent's tracking obligation and never creates a booking or a second
--      shipment lifecycle.
--   3. Pre-booking negotiation threads and versioned offers between the listing
--      Shipper and one Transporter. Acceptance is recorded on the thread; the
--      normal listing/offer/booking flow remains the booking authority.
--   4. Reconciliation of executed contracts that predate the ContractSigned
--      tracking handoff: a confirmed booking whose contract is ACTIVE/EXECUTED
--      and has no tracking record is given one idempotently. The WP-6 trigger then
--      materialises its canonical shipment.
--
-- Deliberately NOT included: a second booking or contract state machine, direct
-- financial scope, amendments that rewrite signed terms, automatic bookings,
-- automatic customs decisions, workers or schedulers.

-- ---------------------------------------------------------------------------
-- 1. Contract amendments
-- ---------------------------------------------------------------------------

create table if not exists logistics_schema.contract_amendments (
  id uuid primary key default gen_random_uuid(),
  amendment_id varchar(80) not null unique,
  contract_id uuid not null
    references logistics_schema.contracts(id) on delete cascade,
  proposed_by uuid not null references auth.users(id),
  change_type varchar(40) not null,
  change_payload jsonb not null default '{}'::jsonb,
  approval_status varchar(20) not null default 'PENDING',
  version_link integer,
  reviewed_by uuid references auth.users(id),
  reviewed_at timestamptz,
  decision_notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.contract_amendments'::regclass
      and conname = 'contract_amendments_change_type_check'
  ) then
    alter table logistics_schema.contract_amendments
      add constraint contract_amendments_change_type_check
      check (change_type in (
        'PRICE_ADJUSTMENT', 'WINDOW_MODIFICATION', 'SERVICE_ADDITION',
        'LIABILITY_REVISION', 'CANCELLATION_RULE_UPDATE'
      ));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.contract_amendments'::regclass
      and conname = 'contract_amendments_status_check'
  ) then
    alter table logistics_schema.contract_amendments
      add constraint contract_amendments_status_check
      check (approval_status in ('PENDING', 'APPROVED', 'REJECTED'));
  end if;
end;
$$;

-- At most one open amendment per contract; versioning is append-only.
create unique index if not exists uq_contract_amendment_pending
  on logistics_schema.contract_amendments (contract_id)
  where approval_status = 'PENDING';

create index if not exists idx_contract_amendments_contract
  on logistics_schema.contract_amendments (contract_id, created_at desc);

comment on table logistics_schema.contract_amendments is
  'I-8 WP-8 versioned contract amendments. Signed terms are not rewritten; an approved amendment advances the contract version and records the delta.';

-- ---------------------------------------------------------------------------
-- 2. Recurring contracts and idempotent child listing generation
-- ---------------------------------------------------------------------------

create table if not exists logistics_schema.recurring_contracts (
  id uuid primary key default gen_random_uuid(),
  recurring_id varchar(80) not null unique,
  parent_contract_id uuid not null
    references logistics_schema.contracts(id) on delete cascade,
  shipper_id uuid not null references auth.users(id),
  transporter_id uuid not null references auth.users(id),
  frequency varchar(20) not null,
  interval_count integer not null default 1,
  start_at timestamptz not null,
  next_generation_at timestamptz not null,
  last_generated_at timestamptz,
  status varchar(20) not null default 'ACTIVE',
  listing_template jsonb not null default '{}'::jsonb,
  tracking_obligation jsonb not null default '{}'::jsonb,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.recurring_contracts'::regclass
      and conname = 'recurring_contracts_frequency_check'
  ) then
    alter table logistics_schema.recurring_contracts
      add constraint recurring_contracts_frequency_check
      check (frequency in ('DAILY', 'WEEKLY', 'MONTHLY'));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.recurring_contracts'::regclass
      and conname = 'recurring_contracts_interval_check'
  ) then
    alter table logistics_schema.recurring_contracts
      add constraint recurring_contracts_interval_check
      check (interval_count > 0);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.recurring_contracts'::regclass
      and conname = 'recurring_contracts_status_check'
  ) then
    alter table logistics_schema.recurring_contracts
      add constraint recurring_contracts_status_check
      check (status in ('ACTIVE', 'PAUSED', 'COMPLETED', 'CANCELLED'));
  end if;
end;
$$;

create unique index if not exists uq_recurring_contract_parent
  on logistics_schema.recurring_contracts (parent_contract_id);

comment on table logistics_schema.recurring_contracts is
  'I-8 WP-8 recurring transport schedules. Each period generates an independent child listing; bookings remain MOD-002 authority.';

create table if not exists logistics_schema.recurring_contract_generations (
  id uuid primary key default gen_random_uuid(),
  recurring_contract_id uuid not null
    references logistics_schema.recurring_contracts(id) on delete cascade,
  period_key varchar(80) not null,
  child_listing_id uuid not null
    references marketplace_schema.listings(id) on delete restrict,
  tracking_obligation jsonb not null default '{}'::jsonb,
  generated_at timestamptz not null default now()
);

create unique index if not exists uq_recurring_generation_period
  on logistics_schema.recurring_contract_generations (recurring_contract_id, period_key);

comment on table logistics_schema.recurring_contract_generations is
  'I-8 WP-8 idempotency ledger: one child listing per recurring schedule and period.';

alter table marketplace_schema.listings
  add column if not exists recurring_contract_id uuid,
  add column if not exists tracking_obligation jsonb;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'marketplace_schema.listings'::regclass
      and conname = 'listings_recurring_contract_id_fkey'
  ) then
    alter table marketplace_schema.listings
      add constraint listings_recurring_contract_id_fkey
      foreign key (recurring_contract_id)
      references logistics_schema.recurring_contracts(id)
      on delete set null;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. Pre-booking negotiation threads
-- ---------------------------------------------------------------------------

create table if not exists logistics_schema.negotiation_threads (
  id uuid primary key default gen_random_uuid(),
  negotiation_id varchar(80) not null unique,
  listing_id uuid not null
    references marketplace_schema.listings(id) on delete cascade,
  shipper_id uuid not null references auth.users(id),
  transporter_id uuid not null references auth.users(id),
  status varchar(30) not null default 'OPEN',
  expiry_timestamp timestamptz not null,
  accepted_offer_id uuid,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.negotiation_threads'::regclass
      and conname = 'negotiation_threads_status_check'
  ) then
    alter table logistics_schema.negotiation_threads
      add constraint negotiation_threads_status_check
      check (status in (
        'OPEN', 'OFFER_SENT', 'COUNTER_OFFER_SENT', 'ACCEPTED', 'REJECTED', 'EXPIRED'
      ));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.negotiation_threads'::regclass
      and conname = 'negotiation_threads_expiry_check'
  ) then
    alter table logistics_schema.negotiation_threads
      add constraint negotiation_threads_expiry_check
      check (expiry_timestamp > created_at);
  end if;
end;
$$;

create unique index if not exists uq_negotiation_thread_active
  on logistics_schema.negotiation_threads (listing_id, shipper_id, transporter_id)
  where status in ('OPEN', 'OFFER_SENT', 'COUNTER_OFFER_SENT');

create table if not exists logistics_schema.negotiation_offers (
  id uuid primary key default gen_random_uuid(),
  negotiation_id uuid not null
    references logistics_schema.negotiation_threads(id) on delete cascade,
  offered_by uuid not null references auth.users(id),
  offered_by_role varchar(20) not null,
  price numeric(14, 2) not null,
  windows jsonb not null default '{}'::jsonb,
  special_handling text[] not null default '{}',
  waiting_time_fee numeric(14, 2),
  additional_services text[] not null default '{}',
  created_at timestamptz not null default now()
);

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.negotiation_offers'::regclass
      and conname = 'negotiation_offers_role_check'
  ) then
    alter table logistics_schema.negotiation_offers
      add constraint negotiation_offers_role_check
      check (offered_by_role in ('SHIPPER', 'TRANSPORTER'));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'logistics_schema.negotiation_offers'::regclass
      and conname = 'negotiation_offers_price_check'
  ) then
    alter table logistics_schema.negotiation_offers
      add constraint negotiation_offers_price_check
      check (price > 0);
  end if;
end;
$$;

create index if not exists idx_negotiation_offers_thread
  on logistics_schema.negotiation_offers (negotiation_id, created_at);

comment on table logistics_schema.negotiation_threads is
  'I-8 WP-8 pre-booking negotiation thread between one listing Shipper and one Transporter.';
comment on table logistics_schema.negotiation_offers is
  'I-8 WP-8 immutable offer/counter-offer versions. Acceptance is recorded on the thread.';

-- ---------------------------------------------------------------------------
-- 4. RLS and privileges
-- ---------------------------------------------------------------------------

alter table logistics_schema.contract_amendments enable row level security;
alter table logistics_schema.recurring_contracts enable row level security;
alter table logistics_schema.recurring_contract_generations enable row level security;
alter table logistics_schema.negotiation_threads enable row level security;
alter table logistics_schema.negotiation_offers enable row level security;

grant select on logistics_schema.contract_amendments to authenticated;
grant select on logistics_schema.recurring_contracts to authenticated;
grant select on logistics_schema.recurring_contract_generations to authenticated;
grant select on logistics_schema.negotiation_threads to authenticated;
grant select on logistics_schema.negotiation_offers to authenticated;

drop policy if exists "Contract amendments party read" on logistics_schema.contract_amendments;
create policy "Contract amendments party read"
  on logistics_schema.contract_amendments
  for select
  to authenticated
  using (
    contract_id in (
      select c.id
      from logistics_schema.contracts c
      join logistics_schema.bookings b on b.id = c.booking_id
      where b.shipper_id = auth.uid() or b.transporter_id = auth.uid()
    )
    or exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
  );

drop policy if exists "Recurring contracts party read" on logistics_schema.recurring_contracts;
create policy "Recurring contracts party read"
  on logistics_schema.recurring_contracts
  for select
  to authenticated
  using (
    shipper_id = auth.uid()
    or transporter_id = auth.uid()
    or exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
  );

drop policy if exists "Recurring generations party read" on logistics_schema.recurring_contract_generations;
create policy "Recurring generations party read"
  on logistics_schema.recurring_contract_generations
  for select
  to authenticated
  using (
    recurring_contract_id in (
      select rc.id from logistics_schema.recurring_contracts rc
      where rc.shipper_id = auth.uid() or rc.transporter_id = auth.uid()
    )
    or exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
  );

drop policy if exists "Negotiation threads party read" on logistics_schema.negotiation_threads;
create policy "Negotiation threads party read"
  on logistics_schema.negotiation_threads
  for select
  to authenticated
  using (
    shipper_id = auth.uid()
    or transporter_id = auth.uid()
    or exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
  );

drop policy if exists "Negotiation offers party read" on logistics_schema.negotiation_offers;
create policy "Negotiation offers party read"
  on logistics_schema.negotiation_offers
  for select
  to authenticated
  using (
    negotiation_id in (
      select nt.id from logistics_schema.negotiation_threads nt
      where nt.shipper_id = auth.uid() or nt.transporter_id = auth.uid()
    )
    or exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
  );

-- ---------------------------------------------------------------------------
-- 5. Authorized amendment functions
-- ---------------------------------------------------------------------------

create or replace function public.propose_contract_amendment(
  p_contract_id uuid,
  p_change_type text,
  p_change_payload jsonb
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(auth.role(), '');
  v_contract logistics_schema.contracts%rowtype;
  v_shipper uuid;
  v_transporter uuid;
  v_amendment_id varchar(80);
  v_id uuid;
begin
  if p_contract_id is null or p_change_type is null then
    raise exception 'INVALID_ARGUMENT: contract and change type are required';
  end if;

  if p_change_type not in (
    'PRICE_ADJUSTMENT', 'WINDOW_MODIFICATION', 'SERVICE_ADDITION',
    'LIABILITY_REVISION', 'CANCELLATION_RULE_UPDATE'
  ) then
    raise exception 'INVALID_CHANGE_TYPE';
  end if;

  if p_change_payload is null or jsonb_typeof(p_change_payload) <> 'object' then
    raise exception 'INVALID_CHANGE_PAYLOAD: an object is required';
  end if;

  select * into v_contract
  from logistics_schema.contracts
  where id = p_contract_id and is_deleted = false;

  if not found then
    raise exception 'CONTRACT_NOT_FOUND';
  end if;

  select b.shipper_id, b.transporter_id
    into v_shipper, v_transporter
  from logistics_schema.bookings b
  where b.id = v_contract.booking_id;

  if v_role <> 'service_role' then
    if v_uid is null then
      raise exception 'UNAUTHORIZED: authentication required';
    end if;
    if v_uid not in (v_shipper, v_transporter) then
      raise exception 'FORBIDDEN: only a contract party may propose an amendment';
    end if;
  end if;

  if v_contract.acceptance_status not in ('ACTIVE', 'AMENDED') then
    raise exception 'CONTRACT_NOT_ACTIVE';
  end if;

  if exists (
    select 1 from logistics_schema.contract_amendments ca
    where ca.contract_id = v_contract.id and ca.approval_status = 'PENDING'
  ) then
    raise exception 'AMENDMENT_ALREADY_PENDING';
  end if;

  v_amendment_id := 'AMD-' || replace(gen_random_uuid()::text, '-', '');

  insert into logistics_schema.contract_amendments
    (amendment_id, contract_id, proposed_by, change_type, change_payload)
  values (v_amendment_id, v_contract.id, coalesce(v_uid, v_contract.created_by, v_shipper),
          p_change_type, p_change_payload)
  returning id into v_id;

  return jsonb_build_object(
    'id', v_id,
    'amendmentId', v_amendment_id,
    'contractId', v_contract.id,
    'changeType', p_change_type,
    'approvalStatus', 'PENDING',
    'proposedBy', v_uid
  );
end;
$function$;

create or replace function public.decide_contract_amendment(
  p_amendment_id uuid,
  p_decision text,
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
  v_amendment logistics_schema.contract_amendments%rowtype;
  v_contract logistics_schema.contracts%rowtype;
  v_shipper uuid;
  v_transporter uuid;
  v_other uuid;
  v_new_version integer;
begin
  if p_amendment_id is null or p_decision not in ('APPROVED', 'REJECTED') then
    raise exception 'INVALID_ARGUMENT: amendment and APPROVED/REJECTED decision are required';
  end if;

  select * into v_amendment
  from logistics_schema.contract_amendments
  where id = p_amendment_id
  for update;

  if not found then
    raise exception 'AMENDMENT_NOT_FOUND';
  end if;

  if v_amendment.approval_status <> 'PENDING' then
    raise exception 'AMENDMENT_ALREADY_DECIDED';
  end if;

  select * into v_contract
  from logistics_schema.contracts
  where id = v_amendment.contract_id and is_deleted = false;

  if not found then
    raise exception 'CONTRACT_NOT_FOUND';
  end if;

  select b.shipper_id, b.transporter_id
    into v_shipper, v_transporter
  from logistics_schema.bookings b
  where b.id = v_contract.booking_id;

  v_other := case when v_amendment.proposed_by = v_shipper then v_transporter else v_shipper end;

  if v_role <> 'service_role' then
    if v_uid is null then
      raise exception 'UNAUTHORIZED: authentication required';
    end if;
    if v_uid <> v_other then
      raise exception 'FORBIDDEN: the counterparty must decide the amendment';
    end if;
  end if;

  if v_contract.acceptance_status not in ('ACTIVE', 'AMENDED') then
    raise exception 'CONTRACT_NOT_ACTIVE';
  end if;

  if p_decision = 'APPROVED' then
    update logistics_schema.contracts
       set version = coalesce(version, 1) + 1,
           updated_by = v_uid,
           updated_at = now()
     where id = v_contract.id
     returning version into v_new_version;

    update logistics_schema.contract_amendments
       set approval_status = 'APPROVED',
           version_link = v_new_version,
           reviewed_by = v_uid,
           reviewed_at = now(),
           decision_notes = p_notes,
           updated_at = now()
     where id = v_amendment.id;

    insert into logistics_schema.tracking_events
      (tracking_id, event_type, event_timestamp, source, metadata)
    select tr.id, 'CONTRACT_AMENDED', now(), 'SYSTEM',
           jsonb_build_object(
             'amendmentId', v_amendment.amendment_id,
             'contractId', v_contract.id,
             'changeType', v_amendment.change_type,
             'version', v_new_version
           )
    from logistics_schema.shipment_tracking_records tr
    where tr.booking_id = v_contract.booking_id
      and tr.is_deleted = false;
  else
    update logistics_schema.contract_amendments
       set approval_status = 'REJECTED',
           reviewed_by = v_uid,
           reviewed_at = now(),
           decision_notes = p_notes,
           updated_at = now()
     where id = v_amendment.id;
  end if;

  return jsonb_build_object(
    'amendmentId', v_amendment.amendment_id,
    'approvalStatus', p_decision,
    'contractVersion', case when p_decision = 'APPROVED' then v_new_version else v_contract.version end,
    'reviewedBy', v_uid
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- 6. Authorized recurring-contract functions
-- ---------------------------------------------------------------------------

create or replace function public.create_recurring_contract(
  p_parent_contract_id uuid,
  p_frequency text,
  p_interval_count integer,
  p_start_at timestamptz,
  p_listing_template jsonb,
  p_tracking_obligation jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(auth.role(), '');
  v_contract logistics_schema.contracts%rowtype;
  v_shipper uuid;
  v_transporter uuid;
  v_recurring_id varchar(80);
  v_id uuid;
begin
  if p_parent_contract_id is null or p_start_at is null then
    raise exception 'INVALID_ARGUMENT: parent contract and start time are required';
  end if;

  if p_frequency not in ('DAILY', 'WEEKLY', 'MONTHLY') then
    raise exception 'INVALID_FREQUENCY';
  end if;

  if p_interval_count is null or p_interval_count <= 0 then
    raise exception 'INVALID_INTERVAL';
  end if;

  if p_listing_template is null or jsonb_typeof(p_listing_template) <> 'object'
     or not (p_listing_template ? 'origin_address')
     or not (p_listing_template ? 'destination_address')
     or not (p_listing_template ? 'cargo_type')
     or not (p_listing_template ? 'weight_kg') then
    raise exception 'INVALID_LISTING_TEMPLATE: origin_address, destination_address, cargo_type and weight_kg are required';
  end if;

  select * into v_contract
  from logistics_schema.contracts
  where id = p_parent_contract_id and is_deleted = false;

  if not found then
    raise exception 'CONTRACT_NOT_FOUND';
  end if;

  select b.shipper_id, b.transporter_id
    into v_shipper, v_transporter
  from logistics_schema.bookings b
  where b.id = v_contract.booking_id;

  if v_role <> 'service_role' then
    if v_uid is null then
      raise exception 'UNAUTHORIZED: authentication required';
    end if;
    if v_uid <> v_shipper then
      raise exception 'FORBIDDEN: only the Shipper may create a recurring schedule';
    end if;
  end if;

  if v_contract.acceptance_status not in ('ACTIVE', 'AMENDED') then
    raise exception 'CONTRACT_NOT_ACTIVE';
  end if;

  v_recurring_id := 'REC-' || replace(gen_random_uuid()::text, '-', '');

  insert into logistics_schema.recurring_contracts
    (recurring_id, parent_contract_id, shipper_id, transporter_id, frequency,
     interval_count, start_at, next_generation_at, listing_template,
     tracking_obligation, created_by)
  values (
    v_recurring_id, v_contract.id, v_shipper, v_transporter, p_frequency,
    p_interval_count, p_start_at, p_start_at, p_listing_template,
    coalesce(p_tracking_obligation, '{}'::jsonb), v_uid
  )
  returning id into v_id;

  return jsonb_build_object(
    'id', v_id,
    'recurringId', v_recurring_id,
    'parentContractId', v_contract.id,
    'frequency', p_frequency,
    'intervalCount', p_interval_count,
    'nextGenerationAt', p_start_at,
    'status', 'ACTIVE'
  );
end;
$function$;

create or replace function public.generate_recurring_listing(
  p_recurring_id uuid,
  p_period_key text default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema', 'marketplace_schema'
as $function$
declare
  v_uid uuid := auth.uid();
  v_role text := coalesce(auth.role(), '');
  v_recurring logistics_schema.recurring_contracts%rowtype;
  v_template jsonb;
  v_period text;
  v_child_id uuid;
  v_next timestamptz;
begin
  if p_recurring_id is null then
    raise exception 'INVALID_ARGUMENT: recurring schedule is required';
  end if;

  select * into v_recurring
  from logistics_schema.recurring_contracts
  where id = p_recurring_id
  for update;

  if not found then
    raise exception 'RECURRING_CONTRACT_NOT_FOUND';
  end if;

  if v_role <> 'service_role' then
    if v_uid is null then
      raise exception 'UNAUTHORIZED: authentication required';
    end if;
    if v_uid <> v_recurring.shipper_id
       and not exists (
         select 1 from app.platform_roles pr
         where pr.user_id = v_uid
           and pr.role in ('ADMIN', 'SUPER_ADMIN')
       ) then
      raise exception 'FORBIDDEN: only the Shipper or governance may generate a recurring listing';
    end if;
  end if;

  if v_recurring.status <> 'ACTIVE' then
    raise exception 'RECURRING_CONTRACT_NOT_ACTIVE';
  end if;

  v_period := coalesce(nullif(p_period_key, ''), to_char(v_recurring.next_generation_at, 'YYYYMMDDHH24MI'));

  if exists (
    select 1 from logistics_schema.recurring_contract_generations g
    where g.recurring_contract_id = v_recurring.id and g.period_key = v_period
  ) then
    raise exception 'PERIOD_ALREADY_GENERATED';
  end if;

  v_template := v_recurring.listing_template;

  insert into marketplace_schema.listings
    (shipper_id, title, description, origin_geo, destination_geo,
     origin_address, destination_address, cargo_type, weight_kg, volume_m3,
     time_window, pricing_model, status, accepted_vehicle_types,
     recurring_contract_id, tracking_obligation, created_by)
  values (
    v_recurring.shipper_id,
    coalesce(v_template->>'title', 'Recurring shipment ' || v_period),
    v_template->>'description',
    coalesce(v_template->'origin_geo', '{}'::jsonb),
    coalesce(v_template->'destination_geo', '{}'::jsonb),
    v_template->>'origin_address',
    v_template->>'destination_address',
    v_template->>'cargo_type',
    (v_template->>'weight_kg')::numeric,
    nullif(v_template->>'volume_m3', '')::numeric,
    coalesce(v_template->'time_window', '{}'::jsonb),
    coalesce(v_template->>'pricing_model', 'FIXED'),
    'DRAFT',
    coalesce(
      array(select jsonb_array_elements_text(v_template->'accepted_vehicle_types')),
      '{}'::text[]
    ),
    v_recurring.id,
    v_recurring.tracking_obligation,
    v_uid
  )
  returning id into v_child_id;

  insert into logistics_schema.recurring_contract_generations
    (recurring_contract_id, period_key, child_listing_id, tracking_obligation)
  values (v_recurring.id, v_period, v_child_id, v_recurring.tracking_obligation);

  v_next := case v_recurring.frequency
    when 'DAILY' then v_recurring.next_generation_at + make_interval(days => v_recurring.interval_count)
    when 'WEEKLY' then v_recurring.next_generation_at + make_interval(days => v_recurring.interval_count * 7)
    else v_recurring.next_generation_at + make_interval(months => v_recurring.interval_count)
  end;

  update logistics_schema.recurring_contracts
     set next_generation_at = v_next,
         last_generated_at = now(),
         updated_at = now()
   where id = v_recurring.id;

  return jsonb_build_object(
    'recurringId', v_recurring.recurring_id,
    'periodKey', v_period,
    'childListingId', v_child_id,
    'nextGenerationAt', v_next,
    'trackingObligation', v_recurring.tracking_obligation
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- 7. Authorized negotiation functions
-- ---------------------------------------------------------------------------

create or replace function public.open_negotiation(
  p_listing_id uuid,
  p_transporter_id uuid,
  p_expiry_timestamp timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema', 'marketplace_schema', 'app'
as $function$
declare
  v_uid uuid := auth.uid();
  v_listing marketplace_schema.listings%rowtype;
  v_expiry timestamptz := coalesce(p_expiry_timestamp, now() + interval '7 days');
  v_negotiation_id varchar(80);
  v_id uuid;
begin
  if p_listing_id is null or p_transporter_id is null then
    raise exception 'INVALID_ARGUMENT: listing and transporter are required';
  end if;

  if v_uid is null then
    raise exception 'UNAUTHORIZED: authentication required';
  end if;

  select * into v_listing
  from marketplace_schema.listings
  where id = p_listing_id and coalesce(is_deleted, false) = false;

  if not found then
    raise exception 'LISTING_NOT_FOUND';
  end if;

  if v_uid <> v_listing.shipper_id and v_uid <> p_transporter_id then
    raise exception 'FORBIDDEN: only the listing Shipper or the named Transporter may open the thread';
  end if;

  if not exists (
    select 1 from app.marketplace_memberships m
    where m.user_id = p_transporter_id and m.role = 'TRANSPORTER'
  ) then
    raise exception 'TRANSPORTER_NOT_ELIGIBLE';
  end if;

  if v_expiry <= now() then
    raise exception 'INVALID_EXPIRY';
  end if;

  if exists (
    select 1 from logistics_schema.negotiation_threads nt
    where nt.listing_id = v_listing.id
      and nt.shipper_id = v_listing.shipper_id
      and nt.transporter_id = p_transporter_id
      and nt.status in ('OPEN', 'OFFER_SENT', 'COUNTER_OFFER_SENT')
  ) then
    raise exception 'NEGOTIATION_ALREADY_OPEN';
  end if;

  v_negotiation_id := 'NEG-' || replace(gen_random_uuid()::text, '-', '');

  insert into logistics_schema.negotiation_threads
    (negotiation_id, listing_id, shipper_id, transporter_id, status, expiry_timestamp, created_by)
  values (
    v_negotiation_id, v_listing.id, v_listing.shipper_id, p_transporter_id,
    'OPEN', v_expiry, v_uid
  )
  returning id into v_id;

  return jsonb_build_object(
    'id', v_id,
    'negotiationId', v_negotiation_id,
    'listingId', v_listing.id,
    'shipperId', v_listing.shipper_id,
    'transporterId', p_transporter_id,
    'status', 'OPEN',
    'expiryTimestamp', v_expiry
  );
end;
$function$;

create or replace function public.submit_negotiation_offer(
  p_negotiation_id uuid,
  p_price numeric,
  p_windows jsonb default '{}'::jsonb,
  p_special_handling text[] default '{}',
  p_waiting_time_fee numeric default null,
  p_additional_services text[] default '{}',
  p_expiry_timestamp timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_uid uuid := auth.uid();
  v_thread logistics_schema.negotiation_threads%rowtype;
  v_role varchar(20);
  v_latest logistics_schema.negotiation_offers%rowtype;
  v_offer_count integer;
  v_next_status varchar(30);
  v_offer_id uuid;
begin
  if p_negotiation_id is null or p_price is null or p_price <= 0 then
    raise exception 'INVALID_ARGUMENT: negotiation and a positive price are required';
  end if;

  select * into v_thread
  from logistics_schema.negotiation_threads
  where id = p_negotiation_id
  for update;

  if not found then
    raise exception 'NEGOTIATION_NOT_FOUND';
  end if;

  if v_thread.expiry_timestamp <= now() then
    update logistics_schema.negotiation_threads
       set status = 'EXPIRED', updated_at = now()
     where id = v_thread.id;
    raise exception 'NEGOTIATION_EXPIRED';
  end if;

  if v_thread.status not in ('OPEN', 'OFFER_SENT', 'COUNTER_OFFER_SENT') then
    raise exception 'NEGOTIATION_CLOSED';
  end if;

  if v_uid = v_thread.shipper_id then
    v_role := 'SHIPPER';
  elsif v_uid = v_thread.transporter_id then
    v_role := 'TRANSPORTER';
  else
    raise exception 'FORBIDDEN: only a negotiation party may submit an offer';
  end if;

  select * into v_latest
  from logistics_schema.negotiation_offers
  where negotiation_id = v_thread.id
  order by created_at desc
  limit 1;

  if found and v_latest.offered_by = v_uid then
    raise exception 'AWAITING_COUNTERPARTY: the same party cannot submit two consecutive offers';
  end if;

  select count(*) into v_offer_count
  from logistics_schema.negotiation_offers
  where negotiation_id = v_thread.id;

  v_next_status := case when v_offer_count = 0 then 'OFFER_SENT' else 'COUNTER_OFFER_SENT' end;

  insert into logistics_schema.negotiation_offers
    (negotiation_id, offered_by, offered_by_role, price, windows,
     special_handling, waiting_time_fee, additional_services)
  values (
    v_thread.id, v_uid, v_role, p_price, coalesce(p_windows, '{}'::jsonb),
    coalesce(p_special_handling, '{}'), p_waiting_time_fee,
    coalesce(p_additional_services, '{}')
  )
  returning id into v_offer_id;

  update logistics_schema.negotiation_threads
     set status = v_next_status,
         expiry_timestamp = coalesce(p_expiry_timestamp, expiry_timestamp),
         updated_at = now()
   where id = v_thread.id;

  return jsonb_build_object(
    'negotiationId', v_thread.negotiation_id,
    'offerId', v_offer_id,
    'status', v_next_status,
    'price', p_price,
    'offeredByRole', v_role
  );
end;
$function$;

create or replace function public.decide_negotiation_offer(
  p_negotiation_id uuid,
  p_offer_id uuid,
  p_decision text
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
declare
  v_uid uuid := auth.uid();
  v_thread logistics_schema.negotiation_threads%rowtype;
  v_offer logistics_schema.negotiation_offers%rowtype;
begin
  if p_negotiation_id is null or p_offer_id is null
     or p_decision not in ('ACCEPTED', 'REJECTED') then
    raise exception 'INVALID_ARGUMENT: negotiation, offer and ACCEPTED/REJECTED decision are required';
  end if;

  select * into v_thread
  from logistics_schema.negotiation_threads
  where id = p_negotiation_id
  for update;

  if not found then
    raise exception 'NEGOTIATION_NOT_FOUND';
  end if;

  if v_thread.expiry_timestamp <= now() then
    update logistics_schema.negotiation_threads
       set status = 'EXPIRED', updated_at = now()
     where id = v_thread.id;
    raise exception 'NEGOTIATION_EXPIRED';
  end if;

  if v_thread.status not in ('OPEN', 'OFFER_SENT', 'COUNTER_OFFER_SENT') then
    raise exception 'NEGOTIATION_CLOSED';
  end if;

  if v_uid not in (v_thread.shipper_id, v_thread.transporter_id) then
    raise exception 'FORBIDDEN: only a negotiation party may decide an offer';
  end if;

  select * into v_offer
  from logistics_schema.negotiation_offers
  where id = p_offer_id and negotiation_id = v_thread.id;

  if not found then
    raise exception 'OFFER_NOT_FOUND';
  end if;

  if v_offer.offered_by = v_uid then
    raise exception 'FORBIDDEN: the offeror cannot decide its own offer';
  end if;

  update logistics_schema.negotiation_threads
     set status = p_decision,
         accepted_offer_id = case when p_decision = 'ACCEPTED' then v_offer.id else accepted_offer_id end,
         updated_at = now()
   where id = v_thread.id;

  return jsonb_build_object(
    'negotiationId', v_thread.negotiation_id,
    'status', p_decision,
    'acceptedOfferId', case when p_decision = 'ACCEPTED' then v_offer.id else null end,
    'price', v_offer.price
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- 8. Reconcile executed contracts that missed the tracking handoff
--
-- Migration 065's ContractSigned RPC is the normal path. Two historical rows
-- predate it or were inserted directly; an executed contract on a confirmed
-- booking is exactly the state in which tracking should already exist. This
-- backfill is idempotent and creates no shipment directly: the WP-6 trigger does.
-- ---------------------------------------------------------------------------

insert into logistics_schema.shipment_tracking_records
  (tracking_ref, booking_id, contract_id, status, visibility_level,
   activated_at, correlation_id, created_at, updated_at)
select
  'TRK-' || to_char(now(), 'YYYYMMDD') || '-' || replace(split_part(gen_random_uuid()::text, '-', 1), '-', ''),
  b.id,
  c.id,
  'CREATED',
  'RESTRICTED',
  now(),
  b.correlation_id,
  now(),
  now()
from logistics_schema.bookings b
join logistics_schema.contracts c on c.id = b.contract_id
where b.status = 'CONFIRMED'
  and b.is_deleted = false
  and c.is_deleted = false
  and c.acceptance_status = 'ACTIVE'
  and c.digital_signature_status = 'EXECUTED'
  and not exists (
    select 1 from logistics_schema.shipment_tracking_records tr
    where tr.booking_id = b.id and tr.is_deleted = false
  );

insert into logistics_schema.tracking_events
  (tracking_id, event_type, event_timestamp, source, state_from, state_to, metadata)
select
  tr.id,
  'TRACKING_INITIALISED',
  now(),
  'SYSTEM',
  null,
  'CREATED',
  jsonb_build_object(
    'booking_id', tr.booking_id,
    'contract_id', tr.contract_id,
    'trigger', 'WP8_EXECUTED_CONTRACT_RECONCILIATION'
  )
from logistics_schema.shipment_tracking_records tr
where tr.created_at >= now() - interval '1 minute'
  and not exists (
    select 1 from logistics_schema.tracking_events te
    where te.tracking_id = tr.id and te.event_type = 'TRACKING_INITIALISED'
  );

-- ---------------------------------------------------------------------------
-- 9. Function privileges and documentation
-- ---------------------------------------------------------------------------

revoke all on function public.propose_contract_amendment(uuid, text, jsonb) from public;
revoke all on function public.decide_contract_amendment(uuid, text, text) from public;
revoke all on function public.create_recurring_contract(uuid, text, integer, timestamptz, jsonb, jsonb) from public;
revoke all on function public.generate_recurring_listing(uuid, text) from public;
revoke all on function public.open_negotiation(uuid, uuid, timestamptz) from public;
revoke all on function public.submit_negotiation_offer(uuid, numeric, jsonb, text[], numeric, text[], timestamptz) from public;
revoke all on function public.decide_negotiation_offer(uuid, uuid, text) from public;

grant execute on function public.propose_contract_amendment(uuid, text, jsonb) to authenticated;
grant execute on function public.decide_contract_amendment(uuid, text, text) to authenticated;
grant execute on function public.create_recurring_contract(uuid, text, integer, timestamptz, jsonb, jsonb) to authenticated;
grant execute on function public.generate_recurring_listing(uuid, text) to authenticated;
grant execute on function public.open_negotiation(uuid, uuid, timestamptz) to authenticated;
grant execute on function public.submit_negotiation_offer(uuid, numeric, jsonb, text[], numeric, text[], timestamptz) to authenticated;
grant execute on function public.decide_negotiation_offer(uuid, uuid, text) to authenticated;
grant execute on function public.propose_contract_amendment(uuid, text, jsonb) to service_role;
grant execute on function public.decide_contract_amendment(uuid, text, text) to service_role;
grant execute on function public.create_recurring_contract(uuid, text, integer, timestamptz, jsonb, jsonb) to service_role;
grant execute on function public.generate_recurring_listing(uuid, text) to service_role;
grant execute on function public.open_negotiation(uuid, uuid, timestamptz) to service_role;
grant execute on function public.submit_negotiation_offer(uuid, numeric, jsonb, text[], numeric, text[], timestamptz) to service_role;
grant execute on function public.decide_negotiation_offer(uuid, uuid, text) to service_role;

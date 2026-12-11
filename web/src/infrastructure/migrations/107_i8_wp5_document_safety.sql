-- NexCargo I-8 Stage C - WP-5 Document Safety Hardening
-- Forward-only development migration.
--
-- Scope (authorized WP-5 only):
--   1. An explicit malware-scan lifecycle on documents:
--        PENDING  - upload accepted, scanning has not produced a verdict
--        CLEAN    - scanning succeeded and found no threat
--        REJECTED - scanning found a threat; document must not be served
--        ERROR    - scanning could not complete; fail closed
--      No scanning provider is configured in this environment, so documents
--      remain PENDING. The application boundary is fail-closed; this migration
--      does not claim that malware scanning is operational.
--   2. A database trust gate: a document may only enter VALIDATED / ACTIVE /
--      APPROVED / SIGNED when scan_status = 'CLEAN' with recorded evidence.
--   3. Immutability at the database boundary:
--        - document_versions are append-only (UPDATE/DELETE rejected);
--        - approved/signed document identity and content references are locked.
--   4. An append-only scan audit trail populated by trigger.
--
-- Deliberately NOT included: OCR, customs processing, expiry automation,
-- external provider onboarding, credential or infrastructure changes.
--
-- Compatibility:
--   - Additive only. Existing documents are not rewritten. Their default
--     scan_status is PENDING, which is fail-closed for download.
--   - WP-1's content_snapshot / change_summary correction is untouched.

alter table logistics_schema.documents
  add column if not exists scan_status varchar(20) not null default 'PENDING',
  add column if not exists scan_engine varchar(100),
  add column if not exists scanned_at timestamptz,
  add column if not exists scan_details jsonb not null default '{}'::jsonb;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'logistics_schema.documents'::regclass
      and conname = 'documents_scan_status_check'
  ) then
    alter table logistics_schema.documents
      add constraint documents_scan_status_check
      check (scan_status in ('PENDING', 'CLEAN', 'REJECTED', 'ERROR'));
  end if;
end;
$$;

comment on column logistics_schema.documents.scan_status is
  'I-8 WP-5 malware-scan lifecycle: PENDING / CLEAN / REJECTED / ERROR. Only CLEAN is downloadable.';
comment on column logistics_schema.documents.scan_engine is
  'Identifier of the scanning adapter that produced the verdict, if any.';
comment on column logistics_schema.documents.scan_details is
  'Structured, non-secret scan verdict detail.';

create table if not exists logistics_schema.document_scan_audit (
  id uuid primary key default gen_random_uuid(),
  document_id varchar(100) not null,
  scan_status varchar(20) not null,
  scan_engine varchar(100),
  detail jsonb not null default '{}'::jsonb,
  actor_id uuid,
  created_at timestamptz not null default now()
);

create index if not exists idx_document_scan_audit_document
  on logistics_schema.document_scan_audit (document_id, created_at desc);

comment on table logistics_schema.document_scan_audit is
  'I-8 WP-5 append-only audit trail of document scan lifecycle transitions.';

alter table logistics_schema.document_scan_audit enable row level security;
grant select on logistics_schema.document_scan_audit to authenticated;

drop policy if exists "Admin superadmin read document scan audit" on logistics_schema.document_scan_audit;
create policy "Admin superadmin read document scan audit"
  on logistics_schema.document_scan_audit
  for select
  to authenticated
  using (
    exists (
      select 1 from app.platform_roles pr
      where pr.user_id = auth.uid()
        and pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')
    )
  );

drop policy if exists "Parties read document scan audit" on logistics_schema.document_scan_audit;
create policy "Parties read document scan audit"
  on logistics_schema.document_scan_audit
  for select
  to authenticated
  using (
    exists (
      select 1
      from logistics_schema.documents d
      left join logistics_schema.bookings b on b.id = d.linked_entity_id
      where d.document_id = document_scan_audit.document_id
        and (
          d.created_by = auth.uid()
          or d.linked_entity_id = auth.uid()
          or b.shipper_id = auth.uid()
          or b.transporter_id = auth.uid()
        )
    )
  );

-- ---------------------------------------------------------------------------
-- Audit trigger: every INSERT and every scan_status transition is recorded.
-- SECURITY DEFINER so the trigger can append regardless of the caller's RLS.
-- ---------------------------------------------------------------------------

create or replace function logistics_schema.audit_document_scan_change()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
begin
  if tg_op = 'INSERT' then
    insert into logistics_schema.document_scan_audit
      (document_id, scan_status, scan_engine, detail, actor_id)
    values (
      new.document_id,
      new.scan_status,
      new.scan_engine,
      jsonb_build_object('event', 'document_created', 'status', new.status),
      auth.uid()
    );
  elsif new.scan_status is distinct from old.scan_status then
    insert into logistics_schema.document_scan_audit
      (document_id, scan_status, scan_engine, detail, actor_id)
    values (
      new.document_id,
      new.scan_status,
      new.scan_engine,
      jsonb_build_object(
        'event', 'scan_status_changed',
        'from', old.scan_status,
        'to', new.scan_status,
        'document_status', new.status
      ),
      auth.uid()
    );
  end if;

  return new;
end;
$function$;

drop trigger if exists trg_documents_scan_audit on logistics_schema.documents;
create trigger trg_documents_scan_audit
  after insert or update on logistics_schema.documents
  for each row
  execute function logistics_schema.audit_document_scan_change();

-- ---------------------------------------------------------------------------
-- Trust gate: a document cannot enter a trusted lifecycle state unless the
-- scan verdict is CLEAN and carries evidence. This is the fail-closed
-- database half of the application download gate.
-- ---------------------------------------------------------------------------

create or replace function logistics_schema.enforce_document_scan_gate()
returns trigger
language plpgsql
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
begin
  if new.scan_status = 'CLEAN'
     and (new.scanned_at is null or new.scan_engine is null) then
    raise exception 'DOCUMENT_SCAN_EVIDENCE_REQUIRED: a CLEAN verdict requires scanned_at and scan_engine';
  end if;

  if (tg_op = 'INSERT' or new.status is distinct from old.status)
     and new.status in ('VALIDATED', 'ACTIVE', 'APPROVED', 'SIGNED')
     and new.scan_status <> 'CLEAN' then
    raise exception 'DOCUMENT_SCAN_REQUIRED: document % cannot enter % without a CLEAN scan verdict',
      new.document_id, new.status;
  end if;

  return new;
end;
$function$;

drop trigger if exists trg_documents_scan_gate on logistics_schema.documents;
create trigger trg_documents_scan_gate
  before insert or update on logistics_schema.documents
  for each row
  execute function logistics_schema.enforce_document_scan_gate();

-- ---------------------------------------------------------------------------
-- Immutability: approved or signed document identity and content references are
-- locked. Status transitions remain allowed (e.g. expiry/archive).
-- ---------------------------------------------------------------------------

create or replace function logistics_schema.enforce_document_immutability()
returns trigger
language plpgsql
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
begin
  if old.status in ('APPROVED', 'SIGNED') then
    if new.document_id is distinct from old.document_id
       or new.document_type is distinct from old.document_type
       or new.linked_entity_type is distinct from old.linked_entity_type
       or new.linked_entity_id is distinct from old.linked_entity_id
       or new.file_reference is distinct from old.file_reference
       or new.file_hash is distinct from old.file_hash
       or new.created_by is distinct from old.created_by then
      raise exception 'DOCUMENT_IMMUTABLE: approved or signed document % is locked against modification', old.document_id;
    end if;
  end if;

  return new;
end;
$function$;

drop trigger if exists trg_documents_immutability on logistics_schema.documents;
create trigger trg_documents_immutability
  before update on logistics_schema.documents
  for each row
  execute function logistics_schema.enforce_document_immutability();

-- Document versions are immutable snapshots. Updates must create a new version
-- (WP-1 path); in-place mutation and deletion are rejected at the database.
create or replace function logistics_schema.enforce_document_version_immutability()
returns trigger
language plpgsql
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
begin
  raise exception 'DOCUMENT_VERSION_IMMUTABLE: document versions are append-only; create a new version instead';
end;
$function$;

drop trigger if exists trg_document_versions_immutable on logistics_schema.document_versions;
create trigger trg_document_versions_immutable
  before update or delete on logistics_schema.document_versions
  for each row
  execute function logistics_schema.enforce_document_version_immutability();

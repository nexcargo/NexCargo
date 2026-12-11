-- NexCargo I-8 Stage D - WP-4 Transporter ownership at the GPS write boundary
-- Forward-only development migration.
--
-- The existing "Driver inserts GPS updates" policy (migration 070) proves that the
-- caller is a Driver holding a PLANNED/ACTIVE assignment for the tracking record.
-- WP-4 additionally requires that the Driver's Transporter is the Transporter that
-- owns the booking. A permissive policy cannot express an AND across policies, so
-- this adds a RESTRICTIVE policy backed by a SECURITY DEFINER predicate. The
-- predicate derives the driver from auth.uid(); it never accepts a caller-supplied
-- driver id and never exposes fleet, driver or booking rows.
--
-- This strengthens, and does not weaken, the existing assignment boundary. It
-- applies to the same authenticated role and the same table, so both online and
-- offline ingestion pass through it.

create or replace function logistics_schema.driver_owns_tracking(p_tracking_id uuid)
returns boolean
language sql
stable
security definer
set search_path to 'pg_catalog', 'public', 'logistics_schema'
as $function$
  select exists (
    select 1
    from logistics_schema.drivers d
    join logistics_schema.fleets f on f.id = d.fleet_id
    join logistics_schema.shipment_tracking_records tr on tr.id = p_tracking_id and tr.is_deleted = false
    join logistics_schema.bookings b on b.id = tr.booking_id
    where d.platform_user_id = auth.uid()
      and f.ownerid = b.transporter_id
  );
$function$;

revoke all on function logistics_schema.driver_owns_tracking(uuid) from public;
grant execute on function logistics_schema.driver_owns_tracking(uuid) to authenticated;

drop policy if exists "Driver GPS transporter ownership" on logistics_schema.gps_location_updates;
create policy "Driver GPS transporter ownership"
  on logistics_schema.gps_location_updates
  as restrictive
  for insert
  to authenticated
  with check (logistics_schema.driver_owns_tracking(tracking_id));

comment on function logistics_schema.driver_owns_tracking(uuid) is
  'I-8 WP-4/070 boundary: the authenticated Driver must belong to the fleet owned by the booking Transporter.';

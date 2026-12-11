-- ============================================================================
-- NexCargo Migration 114 - I-8 OVP-1 public.driver_owns_tracking wrapper
--
-- Purpose:
--   Expose logistics_schema.driver_owns_tracking(uuid) in public so PostgREST
--   RPC calls from OfflineSyncService resolve without 404 PGRST202.
--
-- Security:
--   * SECURITY INVOKER with pinned search_path.
--   * EXECUTE granted to authenticated only; revoked from PUBLIC and anon.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.driver_owns_tracking(p_tracking_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, logistics_schema, pg_temp
AS $$
  SELECT logistics_schema.driver_owns_tracking(p_tracking_id);
$$;

REVOKE ALL ON FUNCTION public.driver_owns_tracking(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.driver_owns_tracking(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.driver_owns_tracking(UUID) TO authenticated;

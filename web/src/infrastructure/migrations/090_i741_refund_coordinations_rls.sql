-- ============================================================================
-- NexCargo Migration 090 - I-7.4.1 refund_coordinations RLS per operation
--
-- Purpose:
--   089 removed MODERATOR from the legacy logistics_schema.refund_coordinations
--   policy but expressed the result as one FOR ALL policy. The governing
--   requirement is that each operation carries its own policy, so read access
--   can be broader than write access and no operation can inherit another's
--   grant. This migration replaces the single policy with one policy per
--   command.
--
-- Access model (unchanged intent, explicit per command):
--   SELECT - governance oversight, the creator, or the recorded recipient.
--   INSERT - ADMIN/SUPER_ADMIN only.
--   UPDATE - ADMIN/SUPER_ADMIN only.
--   DELETE - ADMIN/SUPER_ADMIN only.
--
-- MODERATOR appears in no policy and all direct write privileges remain revoked
-- from authenticated/anon. Existing rows are untouched; no data is deleted.
--
-- ROLLBACK (forward-only file; only with LA authorization):
--   DROP the four policies below and recreate the single governance FOR ALL
--   policy from 089; DELETE FROM supabase_migrations.schema_migrations
--   WHERE name = '090_i741_refund_coordinations_rls';
-- ============================================================================

DO $i741rls_pre$
BEGIN
  IF to_regclass('logistics_schema.refund_coordinations') IS NULL THEN
    RAISE EXCEPTION '090 PRE: logistics_schema.refund_coordinations is absent';
  END IF;
END
$i741rls_pre$;

DROP POLICY IF EXISTS "Refund coordination financial governance access" ON logistics_schema.refund_coordinations;
DROP POLICY IF EXISTS "refund_coordinations_select" ON logistics_schema.refund_coordinations;
DROP POLICY IF EXISTS "refund_coordinations_insert" ON logistics_schema.refund_coordinations;
DROP POLICY IF EXISTS "refund_coordinations_update" ON logistics_schema.refund_coordinations;
DROP POLICY IF EXISTS "refund_coordinations_delete" ON logistics_schema.refund_coordinations;

CREATE POLICY "refund_coordinations_select" ON logistics_schema.refund_coordinations
  FOR SELECT TO authenticated
  USING (
    public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN')
    OR created_by = auth.uid()
    OR recipient_id = auth.uid()
  );

CREATE POLICY "refund_coordinations_insert" ON logistics_schema.refund_coordinations
  FOR INSERT TO authenticated
  WITH CHECK (public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN'));

CREATE POLICY "refund_coordinations_update" ON logistics_schema.refund_coordinations
  FOR UPDATE TO authenticated
  USING (public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN'))
  WITH CHECK (public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN'));

CREATE POLICY "refund_coordinations_delete" ON logistics_schema.refund_coordinations
  FOR DELETE TO authenticated
  USING (public.effective_user_role() IN ('ADMIN', 'SUPER_ADMIN'));

-- Least privilege: reads only. Write policies above are defence in depth in
-- case a future migration grants a write privilege; today no direct write path
-- exists for any role.
GRANT SELECT ON TABLE logistics_schema.refund_coordinations TO authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE logistics_schema.refund_coordinations FROM anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE logistics_schema.refund_coordinations FROM authenticated;

DO $i741rls_post$
DECLARE
  v_cmds TEXT[];
BEGIN
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'logistics_schema.refund_coordinations'::regclass) THEN
    RAISE EXCEPTION '090 POST: RLS is not enabled on refund_coordinations';
  END IF;

  SELECT array_agg(polcmd::text ORDER BY polcmd::text) INTO v_cmds
  FROM pg_policy
  WHERE polrelid = 'logistics_schema.refund_coordinations'::regclass;

  IF v_cmds IS DISTINCT FROM ARRAY['a', 'd', 'r', 'w']::TEXT[] THEN
    RAISE EXCEPTION '090 POST: expected one policy per command (r,w,a,d), got %', v_cmds;
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_policy
    WHERE polrelid = 'logistics_schema.refund_coordinations'::regclass
      AND (COALESCE(pg_get_expr(polqual, polrelid), '') LIKE '%MODERATOR%'
           OR COALESCE(pg_get_expr(polwithcheck, polrelid), '') LIKE '%MODERATOR%')
  ) THEN
    RAISE EXCEPTION '090 POST: a refund_coordinations policy still names MODERATOR';
  END IF;

  IF has_table_privilege('authenticated', 'logistics_schema.refund_coordinations', 'INSERT')
     OR has_table_privilege('authenticated', 'logistics_schema.refund_coordinations', 'UPDATE')
     OR has_table_privilege('authenticated', 'logistics_schema.refund_coordinations', 'DELETE') THEN
    RAISE EXCEPTION '090 POST: authenticated still holds direct write privileges on refund_coordinations';
  END IF;

  IF NOT has_table_privilege('authenticated', 'logistics_schema.refund_coordinations', 'SELECT') THEN
    RAISE EXCEPTION '090 POST: authenticated lost read access to refund_coordinations';
  END IF;
END
$i741rls_post$;

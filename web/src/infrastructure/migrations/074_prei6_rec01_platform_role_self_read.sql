-- ============================================================================
-- PREI6-REC-01 — MODERATOR platform-role visibility
--
-- DEFECT
--   app.platform_roles has exactly one policy, platform_roles_admin (010:90-94),
--   FOR ALL USING public.effective_user_role() IN ('ADMIN','SUPER_ADMIN').
--   Migration 051 granted SELECT on the table to authenticated so that inline
--   policy legs no longer fail with 42501, but the table's own RLS still returns
--   ZERO rows to a MODERATOR session. Every RLS policy that reads
--   `EXISTS (SELECT 1 FROM app.platform_roles WHERE user_id = auth.uid()
--    AND role IN ('MODERATOR', ...))` therefore evaluates FALSE for MODERATOR.
--   Observable as 0 POD rows and HTTP 409 on POD verification while ADMIN and
--   SUPER_ADMIN succeed.
--
-- CHANGE
--   Add ONE scoped self-read policy: an authenticated caller may SELECT its own
--   row from app.platform_roles. Permissive policies are OR-ed, so:
--     * MODERATOR / any platform role resolves its own role and the inline
--       governance legs now evaluate TRUE;
--     * ADMIN / SUPER_ADMIN keep full access through platform_roles_admin;
--     * no caller can read another user's platform role (unless they already
--       hold ADMIN / SUPER_ADMIN);
--     * no caller gains INSERT / UPDATE / DELETE through this policy — it is
--       FOR SELECT only, so role mutation remains ADMIN / SUPER_ADMIN only.
--
-- The table is not exposed through PostgREST (exposed schemas: public,
-- graphql_public), so this adds no client-readable surface beyond the existing
-- service-role/application path.
--
-- No duplicate policy is created: platform_roles_admin is retained unchanged and
-- this file creates exactly one new, distinctly named policy.
--
-- ROLLBACK
--   DROP POLICY IF EXISTS platform_roles_self_read ON app.platform_roles;
-- ============================================================================

CREATE POLICY platform_roles_self_read
  ON app.platform_roles FOR SELECT
  TO authenticated
  USING (user_id = auth.uid());

-- Post-change assertions: self-read policy exists, the admin policy is intact,
-- and RLS remains enabled so the new policy cannot widen access by itself.
DO $prei6_rec01_post$
DECLARE
  v_self  INTEGER;
  v_admin INTEGER;
  v_rls   TEXT;
BEGIN
  SELECT count(*) INTO v_self
    FROM pg_policies
   WHERE schemaname = 'app' AND tablename = 'platform_roles'
     AND policyname = 'platform_roles_self_read' AND cmd = 'SELECT';

  SELECT count(*) INTO v_admin
    FROM pg_policies
   WHERE schemaname = 'app' AND tablename = 'platform_roles'
     AND policyname = 'platform_roles_admin' AND cmd = 'ALL';

  SELECT CASE WHEN relrowsecurity THEN 'rls-on' ELSE 'rls-OFF' END INTO v_rls
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = 'app' AND c.relname = 'platform_roles';

  IF v_self <> 1 THEN
    RAISE EXCEPTION 'PREI6-REC-01 POST: platform_roles_self_read missing or duplicated (%)', v_self;
  END IF;
  IF v_admin <> 1 THEN
    RAISE EXCEPTION 'PREI6-REC-01 POST: platform_roles_admin missing or duplicated (%)', v_admin;
  END IF;
  IF v_rls <> 'rls-on' THEN
    RAISE EXCEPTION 'PREI6-REC-01 POST: app.platform_roles RLS is not enabled (%)', v_rls;
  END IF;
END
$prei6_rec01_post$;

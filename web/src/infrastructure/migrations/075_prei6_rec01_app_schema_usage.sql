-- ============================================================================
-- PREI6-REC-01 (cont.) — app schema USAGE for authenticated policy evaluation
--
-- WHY THIS IS REQUIRED
--   Migration 051 granted SELECT on app.platform_roles to authenticated so that
--   inline RLS legs would stop failing with 42501. Live inspection during the
--   PREI6-REC-01 remediation shows schema app still has no USAGE grant for
--   authenticated (pg_namespace.nspacl IS NULL), so a session evaluating
--     EXISTS (SELECT 1 FROM app.platform_roles ...)
--   fails at schema resolution before the table grant or the new self-read
--   policy can apply.
--
--   USAGE on the schema is a namespace privilege only. It grants no access to any
--   object: authenticated already holds SELECT on app.platform_roles only, and
--   no other app table is granted. anon receives nothing.
--
-- ROLLBACK
--   REVOKE USAGE ON SCHEMA app FROM authenticated;
-- ============================================================================

GRANT USAGE ON SCHEMA app TO authenticated;

DO $prei6_rec01_usage_post$
BEGIN
  IF NOT has_schema_privilege('authenticated', 'app', 'USAGE') THEN
    RAISE EXCEPTION 'PREI6-REC-01 POST: authenticated still lacks USAGE on schema app';
  END IF;
  IF has_schema_privilege('anon', 'app', 'USAGE') THEN
    RAISE EXCEPTION 'PREI6-REC-01 POST: anon unexpectedly holds USAGE on schema app';
  END IF;
END
$prei6_rec01_usage_post$;

-- NexCargo I-8 Stage E - function privilege containment
-- Forward-only development migration.
--
-- Defect found during Stage E recovery verification: the WP-7 and WP-8 RPCs were
-- created in the `public` schema, whose Supabase default ACL grants EXECUTE to
-- `anon`. Revoking from PUBLIC (as migrations 111/112 do) does not remove the
-- explicit anon grant inherited from that default ACL, so `anon` remained able to
-- call all ten functions. The functions still reject a null auth.uid(), so this was
-- not an authorization bypass, but it violated least privilege and diverged from
-- the project convention already recorded by migration 033.
--
-- This migration removes only the unintended anon EXECUTE privilege. The
-- authenticated/service_role grants and all function bodies are unchanged. It is
-- idempotent: REVOKE on a privilege the role does not hold is a no-op.

revoke execute on function public.assign_shipment_corridor(uuid, uuid, text) from anon;
revoke execute on function public.record_border_transition_status(uuid, text, text, integer, uuid, uuid, text) from anon;
revoke execute on function public.record_shipment_compliance_check(uuid, text, text, text[], jsonb, text) from anon;

revoke execute on function public.propose_contract_amendment(uuid, text, jsonb) from anon;
revoke execute on function public.decide_contract_amendment(uuid, text, text) from anon;
revoke execute on function public.create_recurring_contract(uuid, text, integer, timestamptz, jsonb, jsonb) from anon;
revoke execute on function public.generate_recurring_listing(uuid, text) from anon;
revoke execute on function public.open_negotiation(uuid, uuid, timestamptz) from anon;
revoke execute on function public.submit_negotiation_offer(uuid, numeric, jsonb, text[], numeric, text[], timestamptz) from anon;
revoke execute on function public.decide_negotiation_offer(uuid, uuid, text) from anon;

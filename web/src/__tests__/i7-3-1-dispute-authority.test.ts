// I-7.3.1 — Dispute authority & RBAC correction tests
// Covers: the restored `disputes` RBAC resource, operational vs financial action
// separation, MODERATOR financial denial, participant-scoped RLS reads, and the
// database-boundary guards added by migration 086. Live RPC behaviour is verified
// separately against the development project.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { evaluateRBAC } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';

const migration = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/086_i731_dispute_authority.sql'),
  'utf8',
);

const listRoute = readFileSync(resolve(process.cwd(), 'src/app/api/disputes/route.ts'), 'utf8');
const detailRoute = readFileSync(
  resolve(process.cwd(), 'src/app/api/disputes/[id]/route.ts'),
  'utf8',
);
const holdRoute = readFileSync(
  resolve(process.cwd(), 'src/app/api/disputes/[id]/hold/route.ts'),
  'utf8',
);
const resolutionRoute = readFileSync(
  resolve(process.cwd(), 'src/app/api/disputes/[id]/resolution/route.ts'),
  'utf8',
);
const escalateRoute = readFileSync(
  resolve(process.cwd(), 'src/app/api/disputes/[id]/escalate/route.ts'),
  'utf8',
);

const FINANCIAL_ROLES = ['ADMIN', 'SUPER_ADMIN'];
const NON_FINANCIAL_ROLES = ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'DISPATCHER'];

describe('I-7.3.1 — disputes RBAC resource', () => {
  it('registers the previously missing disputes resource', () => {
    for (const role of ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN']) {
      expect(evaluateRBAC(role, 'disputes', 'read').permitted, `${role} read`).toBe(true);
    }
  });

  it('denies DISPATCHER dispute access (no delegation scope maps to disputes)', () => {
    expect(evaluateRBAC('DISPATCHER', 'disputes', 'read').permitted).toBe(false);
  });

  it('allows participants and governance to read disputes', () => {
    for (const role of ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN']) {
      expect(evaluateRBAC(role, 'disputes', 'read').permitted, `${role} read`).toBe(true);
    }
  });

  it('allows dispute creation only for participants and ADMIN/SUPER_ADMIN', () => {
    for (const role of ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN']) {
      expect(evaluateRBAC(role, 'disputes', 'create').permitted, `${role} create`).toBe(true);
    }
    for (const role of ['MODERATOR', 'DISPATCHER']) {
      expect(evaluateRBAC(role, 'disputes', 'create').permitted, `${role} create`).toBe(false);
    }
  });

  it('allows operational dispute update for MODERATOR but never financial resolve', () => {
    expect(evaluateRBAC('MODERATOR', 'disputes', 'update').permitted).toBe(true);
    expect(evaluateRBAC('MODERATOR', 'disputes', 'resolve').permitted).toBe(false);
  });

  it('reserves financial dispute resolution to ADMIN/SUPER_ADMIN', () => {
    for (const role of FINANCIAL_ROLES) {
      expect(evaluateRBAC(role, 'disputes', 'resolve').permitted, `${role} resolve`).toBe(true);
    }
    for (const role of NON_FINANCIAL_ROLES) {
      expect(evaluateRBAC(role, 'disputes', 'resolve').permitted, `${role} resolve`).toBe(false);
    }
  });
});

describe('I-7.3.1 — route authorization wiring', () => {
  it('resolution route uses the financial resolve action, not the operational update action', () => {
    expect(resolutionRoute).toContain("assertApiAuthorization(request, 'disputes', 'resolve')");
    expect(resolutionRoute).not.toContain("assertApiAuthorization(request, 'disputes', 'update')");
  });

  it('resolution route calls the database decision RPC under the caller session', () => {
    expect(resolutionRoute).toContain("rpc('resolve_dispute_financial_outcome'");
    expect(resolutionRoute).toContain("from '@/lib/supabase/server'");
    expect(resolutionRoute).not.toContain('createAdminClient');
    expect(resolutionRoute).not.toContain(".from('escrow_records')");
    expect(resolutionRoute).not.toContain('.update(');
  });

  it('hold route uses the database hold RPC and no longer updates escrow directly', () => {
    expect(holdRoute).toContain("rpc('raise_dispute_hold'");
    expect(holdRoute).not.toContain('createAdminClient');
    expect(holdRoute).not.toContain(".from('escrow_records')");
    expect(holdRoute).not.toContain('.update(');
  });

  it('read routes run under caller-scoped RLS instead of service role', () => {
    expect(listRoute).toContain('await createClient()');
    expect(listRoute).not.toContain('createAdminClient');
    expect(detailRoute).toContain('await createClient()');
    expect(detailRoute).not.toContain('createAdminClient');
  });

  it('dispute creation supplies the NOT NULL case_id and runs under RLS', () => {
    expect(listRoute).toContain('case_id: caseNumber');
    expect(listRoute).not.toContain('createAdminClient');
  });

  it('escalation keeps its explicit MODERATOR/ADMIN/SUPER_ADMIN boundary', () => {
    expect(escalateRoute).toContain("const ESCALATION_ALLOWED_ROLES = ['MODERATOR', 'ADMIN', 'SUPER_ADMIN']");
  });
});

describe('I-7.3.1 — migration 086 database boundary', () => {
  it('grants RLS-enforced dispute access without DELETE', () => {
    expect(migration).toContain(
      'GRANT SELECT, INSERT, UPDATE ON logistics_schema.dispute_cases TO authenticated;',
    );
    expect(migration).not.toMatch(
      /GRANT[^\n]*DELETE[^\n]*logistics_schema\.dispute_cases/i,
    );
  });

  it('adds a decision-authority trigger for resolution metadata', () => {
    expect(migration).toContain('enforce_dispute_decision_authority');
    expect(migration).toContain('trg_dispute_cases_decision_authority');
    expect(migration).toContain('NEW.decision_maker_id IS DISTINCT FROM auth.uid()');
  });

  it('enforces ADMIN/SUPER_ADMIN at the resolution RPC boundary', () => {
    expect(migration).toContain("v_role NOT IN ('ADMIN', 'SUPER_ADMIN')");
    expect(migration).toContain('ACCESS_DENIED: only ADMIN or SUPER_ADMIN may resolve a dispute');
    expect(migration).toContain("IF v_escrow.state <> 'DISPUTE_HOLD'");
  });

  it('excludes MODERATOR from the hold RPC and requires participant ownership', () => {
    expect(migration).toContain("v_role NOT IN ('SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN')");
    expect(migration).toContain('v_is_participant := (v_booking.shipper_id = v_caller OR v_booking.transporter_id = v_caller)');
  });

  it('does not redefine protected I-6/I-7 functions', () => {
    for (const fn of [
      'execute_settlement',
      'approve_settlement',
      'create_settlement_request',
      'advance_escrow_state',
      'confirm_payment_via_webhook',
      'initiate_payment_intent',
    ]) {
      expect(migration).not.toMatch(
        new RegExp(`CREATE\\s+(OR\\s+REPLACE\\s+)?FUNCTION\\s+public\\.${fn}\\b`, 'i'),
      );
    }
  });

  it('grants the new RPCs to authenticated only', () => {
    expect(migration).toContain('GRANT EXECUTE ON FUNCTION public.resolve_dispute_financial_outcome');
    expect(migration).toContain('GRANT EXECUTE ON FUNCTION public.raise_dispute_hold');
    for (const fn of ['resolve_dispute_financial_outcome', 'raise_dispute_hold']) {
      expect(migration).toContain(
        `REVOKE ALL ON FUNCTION public.${fn}`,
      );
    }
    expect(migration).toContain('FROM service_role;');
    expect(migration).toContain('FROM anon;');
  });

  it('does not claim external funds movement', () => {
    expect(migration).toContain("'funds_moved', false");
    expect(migration).toContain("'external_execution', 'AUTHORISED_PAYMENT_PROVIDER_ONLY'");
  });
});

// NexCargo I-7.1 — Payment database restoration regression guard.
//
// Static inspection of migration 082 (the same convention as the I-6 migration
// guards). It is NOT live-database verification: the live catalog re-measure and
// the authorized RPC acceptance probes are recorded separately in the I-7.1
// evidence. What this suite proves is that the migration artifact:
//   1. restores exactly the four missing payment helpers;
//   2. never redefines the three protected I-6 settlement functions;
//   3. keeps SECURITY DEFINER + pinned search_path on every restored function;
//   4. uses the platform role resolvers rather than the transport JWT role;
//   5. enforces ownership, state, method, amount/currency and fee validation;
//   6. confirms payments atomically with an idempotent balanced ledger pair;
//   7. applies least-privilege EXECUTE grants;
//   8. carries post-state assertions for I-6 non-regression.

import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const migration = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/082_i7_payment_restoration.sql'),
  'utf8',
);

const functionBody = (name: string): string => {
  const start = migration.indexOf(`FUNCTION public.${name}(`);
  expect(start, `${name} definition is missing`).toBeGreaterThan(-1);
  const end = migration.indexOf('$function$;', start);
  expect(end, `${name} body terminator is missing`).toBeGreaterThan(start);
  return migration.slice(start, end);
};

// Executable SQL with line comments stripped. Header comments legitimately name
// the things the migration refuses to do (e.g. "instead of auth.jwt()->>'role'").
const code = migration.replace(/--[^\n]*/g, '');

describe('I-7.1 migration 082 — restored functions', () => {
  it('restores the four missing functions with the intended signatures', () => {
    expect(migration).toContain(
      'CREATE OR REPLACE FUNCTION public.initiate_payment_intent(\n    p_escrow_id UUID,\n    p_payment_method VARCHAR,',
    );
    expect(migration).toContain(
      'CREATE OR REPLACE FUNCTION public.confirm_payment_via_webhook(\n    p_payment_intent_id UUID,\n    p_provider_reference VARCHAR,\n    p_callback_status VARCHAR,',
    );
    expect(migration).toContain(
      'CREATE OR REPLACE FUNCTION public.get_escrow_with_details(\n    p_escrow_id UUID\n)',
    );
    expect(migration).toContain(
      'CREATE OR REPLACE FUNCTION public.update_platform_fee_config(\n    p_fee_percentage DECIMAL(5,2),',
    );
  });

  it('never redefines, replaces or removes the protected I-6 settlement functions', () => {
    expect(code).not.toContain('FUNCTION public.execute_settlement');
    expect(code).not.toContain('FUNCTION public.approve_settlement');
    expect(code).not.toContain('FUNCTION public.create_settlement_request');
    // 030 must never be replayed wholesale.
    expect(code).not.toContain('030_c4_financial_execution.sql');
    expect(code).not.toMatch(/\\i\s.*030/);
  });

  it('marks every restored function SECURITY DEFINER with a pinned search_path', () => {
    for (const name of [
      'initiate_payment_intent',
      'confirm_payment_via_webhook',
      'get_escrow_with_details',
      'update_platform_fee_config',
    ]) {
      const body = functionBody(name);
      const header = migration.slice(
        migration.indexOf(`FUNCTION public.${name}(`),
        migration.indexOf('AS $function$', migration.indexOf(`FUNCTION public.${name}(`)),
      );
      expect(header).toContain('SECURITY DEFINER');
      expect(header).toContain("SET search_path TO 'pg_catalog', 'public'");
      expect(body.length).toBeGreaterThan(200);
    }
  });

  it('uses platform role resolvers, never the transport JWT role claim', () => {
    expect(code).not.toContain("auth.jwt()->>'role'");
    expect(code).not.toContain("auth.jwt()");
    expect(functionBody('initiate_payment_intent')).toContain('public.effective_user_role()');
    expect(functionBody('get_escrow_with_details')).toContain('public.effective_user_role()');
    expect(functionBody('update_platform_fee_config')).toContain('public.effective_user_role()');
  });
});

describe('I-7.1 migration 082 — payment initiation', () => {
  const body = functionBody('initiate_payment_intent');

  it('requires an authenticated actor and validates escrow ownership', () => {
    expect(body).toContain('v_caller := auth.uid();');
    expect(body).toContain('UNAUTHORIZED: no authenticated user');
    expect(body).toContain('v_caller = v_escrow.created_by');
    expect(body).toContain('v_caller = v_booking.shipper_id');
    expect(body).toContain("v_role IN ('ADMIN', 'SUPER_ADMIN')");
    expect(body).toContain('ACCESS_DENIED: caller is not authorized to initiate payment');
  });

  it('excludes MODERATOR from financial initiation', () => {
    expect(body).not.toContain("'MODERATOR'");
  });

  it('derives amount/currency from escrow and validates method, amount and state', () => {
    expect(body).toContain('v_escrow.amount');
    expect(body).toContain('v_escrow.currency');
    expect(body).toContain("'MPESA', 'MKESH', 'EMOLA', 'CARD', 'PAYPAL', 'BANK_TRANSFER'");
    expect(body).toContain('INVALID_PAYMENT_METHOD');
    expect(body).toContain('INVALID_ESCROW_AMOUNT');
    expect(body).toContain('INVALID_ESCROW_CURRENCY');
    expect(body).toContain("v_escrow.state NOT IN ('PENDING_CREATION', 'FUNDS_INITIATED')");
  });

  it('is idempotent on an active intent and serialises on the escrow lock', () => {
    expect(body).toContain('FOR UPDATE');
    expect(body).toContain("status IN ('INITIATED', 'PENDING')");
    expect(body).toContain('existing_payment_intent');
  });
});

describe('I-7.1 migration 082 — payment confirmation', () => {
  const body = functionBody('confirm_payment_via_webhook');

  it('is restricted to the trusted service_role webhook ingress and denies anon + authenticated self-confirmation', () => {
    expect(body).toContain("auth.role(), '') = 'service_role'");
    expect(body).toContain(
      'UNAUTHORIZED: payment confirmation requires the trusted service_role webhook ingress',
    );
    expect(body).not.toContain('v_authorized');
    expect(migration).toContain(
      'GRANT EXECUTE ON FUNCTION public.confirm_payment_via_webhook(UUID, VARCHAR, VARCHAR, UUID) TO service_role;',
    );
    expect(migration).toContain(
      'REVOKE ALL ON FUNCTION public.confirm_payment_via_webhook(UUID, VARCHAR, VARCHAR, UUID) FROM anon;',
    );
    expect(migration).toContain(
      'REVOKE ALL ON FUNCTION public.confirm_payment_via_webhook(UUID, VARCHAR, VARCHAR, UUID) FROM authenticated;',
    );
  });

  it('is idempotent for duplicate success and failure callbacks', () => {
    expect(body).toContain("IF v_intent.status = 'CONFIRMED' THEN");
    expect(body).toContain('payment_already_confirmed');
    expect(body).toContain("IF v_intent.status = 'FAILED' THEN");
    expect(body).toContain('payment_already_failed');
    expect(body).toContain('FOR UPDATE');
  });

  it('rejects a second confirmation once the escrow is already funded', () => {
    expect(body).toContain('ESCROW_ALREADY_FUNDED');
    expect(body).toContain(
      "NOT IN ('PENDING_CREATION', 'FUNDS_INITIATED', 'FUNDS_CONFIRMED')",
    );
  });

  it('validates callback status and requires a provider reference', () => {
    expect(body).toContain("'COMPLETED', 'CONFIRMED', 'SUCCESS'");
    expect(body).toContain("'FAILED', 'CANCELLED', 'REJECTED'");
    expect(body).toContain('INVALID_CALLBACK_STATUS');
    expect(body).toContain('INVALID_PROVIDER_REFERENCE');
  });

  it('atomically updates intent, escrow and a balanced double-entry ledger pair', () => {
    expect(body).toContain("SET status = 'CONFIRMED'");
    expect(body).toContain("'FUNDS_INITIATED'");
    expect(body).toContain("'FUNDS_CONFIRMED'");
    expect(body).toContain("'FUNDS_LOCKED'");
    expect(body).toContain("v_txn_ref := 'TXN-PAY-'");
    expect(body).toContain("'DEBIT'");
    expect(body).toContain("'CREDIT'");
    expect(body).toContain('is not balanced');
    expect(body).toContain('does not have exactly one balanced ledger pair');
  });

  it('does not force an illegal reverse escrow transition on failure', () => {
    const failureStart = body.indexOf("IF v_status IN ('FAILED', 'CANCELLED', 'REJECTED') THEN");
    const successStart = body.indexOf("IF v_status NOT IN ('COMPLETED', 'CONFIRMED', 'SUCCESS') THEN");
    expect(failureStart).toBeGreaterThan(-1);
    expect(successStart).toBeGreaterThan(failureStart);
    const failureBlock = body.slice(failureStart, successStart);
    expect(failureBlock).not.toContain('advance_escrow_state');
    expect(failureBlock).not.toContain("'PENDING_CREATION'");
  });
});

describe('I-7.1 migration 082 — escrow reads and fee configuration', () => {
  it('authorizes escrow reads against escrow creator / booking parties / governance', () => {
    const body = functionBody('get_escrow_with_details');
    expect(body).toContain('v_caller := auth.uid();');
    expect(body).toContain('v_caller = v_escrow.created_by');
    expect(body).toContain('v_caller = v_booking.shipper_id');
    expect(body).toContain('v_caller = v_booking.transporter_id');
    expect(body).toContain("v_role IN ('ADMIN', 'SUPER_ADMIN', 'MODERATOR')");
    expect(body).toContain('ACCESS_DENIED: caller is not authorized to read escrow');
  });

  it('restricts fee configuration to SUPER_ADMIN and validates the range', () => {
    const body = functionBody('update_platform_fee_config');
    expect(body).toContain("v_user_role <> 'SUPER_ADMIN'");
    expect(body).toContain('ACCESS_DENIED_FEE_CONFIG');
    expect(body).toContain('p_fee_percentage < 0 OR p_fee_percentage > 50');
    expect(body).toContain('INVALID_FEE_PERCENTAGE');
    expect(body).toContain('fee_config_already_set');
    // Live schema has UNIQUE(key): the change must be an in-place UPDATE.
    expect(body).toContain('UPDATE financial_schema.platform_fee_config');
    expect(body).not.toContain('INSERT INTO financial_schema.platform_fee_config');
  });
});

describe('I-7.1 escrow read repairs (083/084)', () => {
  const repair = readFileSync(
    resolve(process.cwd(), 'src/infrastructure/migrations/084_i7_escrow_read_type_repair.sql'),
    'utf8',
  );

  it('repairs only get_escrow_with_details and casts both aggregates to jsonb', () => {
    expect(repair).toContain('CREATE OR REPLACE FUNCTION public.get_escrow_with_details(');
    expect(repair).not.toContain('initiate_payment_intent');
    expect(repair).not.toContain('confirm_payment_via_webhook');
    expect(repair).not.toContain('update_platform_fee_config');
    expect(repair).toContain(')::jsonb AS intents');
    expect(repair).toContain(')::jsonb AS requests');
    expect(repair).toContain('SECURITY DEFINER');
    expect(repair).toContain("SET search_path TO 'pg_catalog', 'public'");
  });
});

describe('I-7.1 webhook ingress hardening (H2)', () => {
  const route = readFileSync(
    resolve(process.cwd(), 'src/app/api/webhooks/payment/route.ts'),
    'utf8',
  );

  it('fails closed when the signature or configured secret is missing', () => {
    expect(route).toContain('if (!expectedSignature || !WEBHOOK_SECRET) return false;');
    expect(route).not.toContain("return true; // Allow unsigned in sandbox mode");
    expect(route).not.toContain('c4-mock-secret-do-not-use-in-production');
  });

  it('only records a callback as processed after the RPC succeeds', () => {
    const firstStore = route.indexOf("storeProcessedEvent(eventId, referenceId, 'COMPLETED')");
    const firstRpc = route.indexOf('rpc/confirm_payment_via_webhook');
    expect(firstRpc).toBeGreaterThan(-1);
    expect(firstStore).toBeGreaterThan(firstRpc);
    expect(route).toContain('httpStatus: 502');
  });
});

describe('I-7.1 migration 082 — grants and I-6 non-regression', () => {
  it('applies least-privilege EXECUTE grants to the three user-facing functions', () => {
    for (const sig of [
      'public.initiate_payment_intent(UUID, VARCHAR, UUID)',
      'public.get_escrow_with_details(UUID)',
      'public.update_platform_fee_config(DECIMAL, UUID)',
    ]) {
      expect(migration).toContain(`REVOKE ALL ON FUNCTION ${sig} FROM PUBLIC;`);
      expect(migration).toContain(`REVOKE ALL ON FUNCTION ${sig} FROM anon;`);
      expect(migration).toContain(`REVOKE ALL ON FUNCTION ${sig} FROM service_role;`);
      expect(migration).toContain(`GRANT EXECUTE ON FUNCTION ${sig} TO authenticated;`);
    }
  });

  it('asserts I-6 settlement protections in the post-state block', () => {
    expect(migration).toContain('execute_settlement lost the D-I6-02 contract gate');
    expect(migration).toContain('execute_settlement lost ADMIN/SUPER_ADMIN financial authority');
    expect(migration).toContain('execute_settlement re-admitted MODERATOR');
    expect(migration).toContain('execute_settlement lost the RELEASE_ELIGIBLE transition');
    expect(migration).toContain('approve_settlement lost its SUPER_ADMIN-only authority');
    expect(migration).toContain('create_settlement_request lost the D-I6-02 contract gate');
    expect(migration).toContain('financial RLS is not enabled');
  });

  it('does not change RLS policies, audit triggers or table definitions', () => {
    expect(migration).not.toMatch(/CREATE POLICY/i);
    expect(migration).not.toMatch(/ALTER TABLE/i);
    expect(migration).not.toMatch(/CREATE TRIGGER/i);
    expect(migration).not.toMatch(/DROP (TABLE|POLICY|TRIGGER)/i);
    expect(migration).not.toMatch(/CREATE TABLE/i);
  });
});

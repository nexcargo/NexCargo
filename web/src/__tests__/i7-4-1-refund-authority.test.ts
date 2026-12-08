// I-7.4.1 — Refund Authority & State-Boundary Correction
// Static migration guards + application-layer unit tests.
//
// These prove the authority boundary and the request/authorize/reject call graph.
// Database-enforced outcomes (RLS, amount bounds, idempotency, concurrency) were
// verified separately against the development project in rolled-back transactions.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { evaluateRBAC } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';

const { createClientMock } = vi.hoisted(() => ({ createClientMock: vi.fn() }));

vi.mock('@/lib/supabase/server', () => ({
  createClient: createClientMock,
  SESSION_COOKIE_OPTIONS: { path: '/', httpOnly: true, sameSite: 'lax', secure: true },
}));

import {
  RefundAuthorizationService,
  FORBIDDEN_CLIENT_REFUND_FIELDS,
} from '@/infrastructure/services/refund-authorization-service';

const read = (relative: string) => readFileSync(resolve(process.cwd(), relative), 'utf8');

const migration = read('src/infrastructure/migrations/089_i741_refund_authority.sql');
const coordinationsRlsMigration = read('src/infrastructure/migrations/090_i741_refund_coordinations_rls.sql');
const settlementRoute = read('src/app/api/settlements/route.ts');
const settlementService = read('src/infrastructure/services/settlement-execution-service.ts');
const refundServiceSource = read('src/infrastructure/services/refund-authorization-service.ts');
const authorizeRoute = read('src/app/api/refunds/[id]/authorize/route.ts');
const rejectRoute = read('src/app/api/refunds/[id]/reject/route.ts');

const ESCROW_ID = '11111111-1111-4111-8111-111111111111';
const INTENT_ID = '22222222-2222-4222-8222-222222222222';
const RECIPIENT_ID = '33333333-3333-4333-8333-333333333333';
const REFUND_ID = '44444444-4444-4444-8444-444444444444';

let rpcCalls: Array<[string, Record<string, unknown>]>;
let rpcResult: { data: unknown; error: { message: string } | null };

beforeEach(() => {
  rpcCalls = [];
  rpcResult = { data: null, error: null };
  createClientMock.mockReset();
  createClientMock.mockResolvedValue({
    rpc: async (fn: string, args: Record<string, unknown>) => {
      rpcCalls.push([fn, args]);
      return rpcResult;
    },
  });
});

describe('I-7.4.1 — dedicated refund model', () => {
  it('creates financial_schema.refund_instructions with real foreign keys', () => {
    expect(migration).toContain('CREATE TABLE financial_schema.refund_instructions');
    expect(migration).toContain('REFERENCES financial_schema.escrow_records(id)');
    expect(migration).toContain('REFERENCES financial_schema.payment_intents(id)');
    expect(migration).toContain('REFERENCES logistics_schema.dispute_cases(id)');
    expect(migration).toContain('REFERENCES auth.users(id)');
  });

  it('distinguishes requested, authorized, rejected, awaiting external and confirmed', () => {
    for (const status of ['REQUESTED', 'AUTHORIZED', 'REJECTED', 'AWAITING_EXTERNAL_CONFIRMATION', 'CONFIRMED']) {
      expect(migration).toContain(`'${status}'`);
    }
  });

  it('enforces positive amounts, currency length and refund type', () => {
    expect(migration).toContain('amount NUMERIC(12,2) NOT NULL CHECK (amount > 0)');
    expect(migration).toContain('currency VARCHAR(3) NOT NULL CHECK (char_length(currency) = 3)');
    expect(migration).toContain("refund_type IN ('FULL', 'PARTIAL')");
  });

  it('requires authority metadata for authorized and rejected states', () => {
    expect(migration).toContain('refund_instructions_status_authority_check');
    expect(migration).toContain('refund_instructions_status_rejection_check');
    expect(migration).toContain('refund_instructions_status_confirmation_check');
  });

  it('grants no direct write access to the refund table', () => {
    expect(migration).toContain('REVOKE ALL ON TABLE financial_schema.refund_instructions FROM authenticated;');
    expect(migration).toContain('GRANT SELECT ON TABLE financial_schema.refund_instructions TO authenticated;');
    expect(migration).not.toContain('GRANT INSERT ON TABLE financial_schema.refund_instructions');
    expect(migration).not.toContain('GRANT UPDATE ON TABLE financial_schema.refund_instructions');
    expect(migration).not.toContain('GRANT DELETE ON TABLE financial_schema.refund_instructions');
  });
});

describe('I-7.4.1 — amount bounds and original payment evidence', () => {
  it('binds the refund to a confirmed payment intent, not internal ledger inference', () => {
    expect(migration).toContain("v_intent.status <> 'CONFIRMED'");
    expect(migration).toContain('ORIGINAL_PAYMENT_NOT_CONFIRMED');
    expect(migration).toContain('v_intent.escrow_id IS DISTINCT FROM p_escrow_id');
  });

  it('locks rows and bounds the amount to the remaining refundable balance', () => {
    expect(migration).toContain('FROM financial_schema.payment_intents');
    expect(migration).toMatch(/FOR UPDATE;/);
    expect(migration).toContain('REFUND_EXCEEDS_REFUNDABLE_BALANCE');
    expect(migration).toContain('REFUNDABLE_BALANCE_EXHAUSTED');
    expect(migration).toContain("status IN ('AUTHORIZED', 'AWAITING_EXTERNAL_CONFIRMATION', 'CONFIRMED')");
  });

  it('preserves a dispute reference without letting a decision execute a refund', () => {
    expect(migration).toContain('DISPUTE_DOES_NOT_SUPPORT_REFUND');
    expect(migration).toContain("resolution_outcome NOT IN ('REFUND_TO_SHIPPER', 'SPLIT_SETTLEMENT')");
    const authorizeStart = migration.indexOf('CREATE OR REPLACE FUNCTION public.authorize_refund_request');
    const authorizeEnd = migration.indexOf('CREATE OR REPLACE FUNCTION public.reject_refund_request');
    const authorizeBody = migration.slice(authorizeStart, authorizeEnd);
    expect(authorizeBody).not.toContain('UPDATE financial_schema.escrow_records');
    expect(authorizeBody).not.toContain('INSERT INTO financial_schema.financial_ledger_entries');
  });
});

describe('I-7.4.1 — refund authorization authority', () => {
  it('reserves authorize/reject to ADMIN and SUPER_ADMIN', () => {
    expect(migration).toContain("ACCESS_DENIED: only ADMIN or SUPER_ADMIN may authorize a refund");
    expect(migration).toContain("ACCESS_DENIED: only ADMIN or SUPER_ADMIN may reject a refund");
    expect(migration).toContain("IF v_role NOT IN ('ADMIN', 'SUPER_ADMIN') THEN");
  });

  it('excludes MODERATOR from every refund RBAC resource and action', () => {
    for (const resource of ['refund_request', 'refund_read', 'refund_authorize', 'refund_reject']) {
      expect(evaluateRBAC('MODERATOR', resource, resource).permitted).toBe(false);
    }
    expect(evaluateRBAC('MODERATOR', 'refund_authorize', 'refund_authorize').permitted).toBe(false);
    expect(evaluateRBAC('MODERATOR', 'settlement_execute', 'execute').permitted).toBe(false);
  });

  it('allows participants to request but not authorize', () => {
    expect(evaluateRBAC('SHIPPER', 'refund_request', 'refund_request').permitted).toBe(true);
    expect(evaluateRBAC('TRANSPORTER', 'refund_request', 'refund_request').permitted).toBe(true);
    expect(evaluateRBAC('SHIPPER', 'refund_authorize', 'refund_authorize').permitted).toBe(false);
  });

  it('lets ADMIN and SUPER_ADMIN authorize and reject', () => {
    for (const role of ['ADMIN', 'SUPER_ADMIN']) {
      expect(evaluateRBAC(role, 'refund_authorize', 'refund_authorize').permitted).toBe(true);
      expect(evaluateRBAC(role, 'refund_reject', 'refund_reject').permitted).toBe(true);
    }
  });

  it('makes refund_coordinations governance-only and grants no writes', () => {
    expect(migration).toContain('DROP POLICY IF EXISTS "Moderator admin full refund coordination access"');
    expect(migration).toContain('REVOKE INSERT, UPDATE, DELETE ON TABLE logistics_schema.refund_coordinations FROM authenticated;');
  });

  it('defines refund_coordinations RLS independently per operation', () => {
    for (const [policy, command] of [
      ['refund_coordinations_select', 'FOR SELECT'],
      ['refund_coordinations_insert', 'FOR INSERT'],
      ['refund_coordinations_update', 'FOR UPDATE'],
      ['refund_coordinations_delete', 'FOR DELETE'],
    ]) {
      expect(coordinationsRlsMigration).toContain(`CREATE POLICY "${policy}"`);
      expect(coordinationsRlsMigration).toContain(command);
    }
    expect(coordinationsRlsMigration).not.toMatch(/CREATE POLICY "refund_coordinations_[a-z]+" ON[^;]*FOR ALL/);
    expect(coordinationsRlsMigration).toContain('LIKE \'%MODERATOR%\'');
  });
});

describe('I-7.4.1 — REFUND is not a settlement', () => {
  it('rejects REFUND in creation, instruction and confirmation paths', () => {
    expect(migration).toContain('REFUND_REQUIRES_DEDICATED_WORKFLOW');
    expect(migration).toContain('REFUND_NOT_SETTLEMENT');
    const executeStart = migration.indexOf('CREATE OR REPLACE FUNCTION public.execute_settlement');
    const executeEnd = migration.indexOf('CREATE OR REPLACE FUNCTION public.confirm_settlement_via_webhook');
    expect(migration.slice(executeStart, executeEnd)).toContain("settlement_type = 'REFUND'");
    const confirmStart = migration.indexOf('CREATE OR REPLACE FUNCTION public.confirm_settlement_via_webhook');
    const confirmEnd = migration.indexOf('CREATE OR REPLACE FUNCTION public.create_settlement_request');
    expect(migration.slice(confirmStart, confirmEnd)).toContain("settlement_type = 'REFUND'");
  });

  it('removes REFUND from the application settlement allow-list and types', () => {
    expect(settlementRoute).not.toContain("'FULL', 'MILESTONE', 'REFUND'");
    expect(settlementService).not.toContain("'FULL', 'MILESTONE', 'REFUND'");
    expect(settlementRoute).toContain("=== 'REFUND'");
    expect(settlementService).toContain("=== 'REFUND'");
  });
});

describe('I-7.4.1 — refund service writes only through authority RPCs', () => {
  it('records a request via create_refund_request without authorization fields', async () => {
    rpcResult = {
      data: {
        success: true,
        action: 'refund_request_created',
        refund_id: REFUND_ID,
        refund_reference: 'RFD-test',
        status: 'REQUESTED',
        amount: 50,
        currency: 'MZN',
        funds_moved: false,
        external_execution: 'NOT_SUBMITTED',
        message: 'recorded',
      },
      error: null,
    };

    const service = new RefundAuthorizationService();
    const result = await service.createRequest({
      escrowId: ESCROW_ID,
      paymentIntentId: INTENT_ID,
      refundType: 'PARTIAL',
      amount: 50,
      recipientId: RECIPIENT_ID,
      idempotencyKey: 'idem-1',
    });

    expect(rpcCalls).toHaveLength(1);
    expect(rpcCalls[0][0]).toBe('create_refund_request');
    expect(rpcCalls[0][1]).toMatchObject({
      p_escrow_id: ESCROW_ID,
      p_payment_intent_id: INTENT_ID,
      p_refund_type: 'PARTIAL',
      p_amount: 50,
      p_idempotency_key: 'idem-1',
    });
    expect(result.success).toBe(true);
    expect(result.status).toBe('REQUESTED');
    expect(result.fundsMoved).toBe(false);
  });

  it('never lets a stated success imply funds moved', async () => {
    rpcResult = {
      data: { success: true, action: 'refund_authorized', status: 'AUTHORIZED', funds_moved: true },
      error: null,
    };
    const result = await new RefundAuthorizationService().authorize(REFUND_ID);
    expect(result.fundsMoved).toBe(false);
    expect(rpcCalls[0][0]).toBe('authorize_refund_request');
  });

  it('rejects non-positive amounts before reaching the database', async () => {
    const result = await new RefundAuthorizationService().createRequest({
      escrowId: ESCROW_ID,
      paymentIntentId: INTENT_ID,
      refundType: 'PARTIAL',
      amount: 0,
      recipientId: RECIPIENT_ID,
      idempotencyKey: 'idem-2',
    });
    expect(result.success).toBe(false);
    expect(rpcCalls).toHaveLength(0);
  });

  it('rejects a FULL refund type not offered by the RPC contract', async () => {
    const result = await new RefundAuthorizationService().createRequest({
      escrowId: ESCROW_ID,
      paymentIntentId: INTENT_ID,
      refundType: 'SPLIT_SETTLEMENT',
      amount: 10,
      recipientId: RECIPIENT_ID,
      idempotencyKey: 'idem-3',
    });
    expect(result.success).toBe(false);
    expect(rpcCalls).toHaveLength(0);
  });

  it('requires a rejection reason and calls reject_refund_request', async () => {
    rpcResult = { data: { success: true, action: 'refund_rejected', status: 'REJECTED' }, error: null };
    const service = new RefundAuthorizationService();

    const missing = await service.reject(REFUND_ID, '   ');
    expect(missing.success).toBe(false);
    expect(rpcCalls).toHaveLength(0);

    const result = await service.reject(REFUND_ID, 'Insufficient evidence');
    expect(rpcCalls[0][0]).toBe('reject_refund_request');
    expect(result.status).toBe('REJECTED');
    expect(result.fundsMoved).toBe(false);
  });

  it('surfaces RPC authority denials without converting them to success', async () => {
    rpcResult = { data: null, error: { message: 'ACCESS_DENIED: only ADMIN or SUPER_ADMIN may authorize a refund' } };
    const result = await new RefundAuthorizationService().authorize(REFUND_ID);
    expect(result.success).toBe(false);
    expect(result.message).toContain('ACCESS_DENIED');
  });
});

describe('I-7.4.1 — application guards against client-supplied execution fields', () => {
  it('declares authority/confirmation fields as forbidden client input', () => {
    for (const field of ['status', 'authorized_by', 'external_execution_reference', 'external_confirmation_status', 'currency']) {
      expect(FORBIDDEN_CLIENT_REFUND_FIELDS).toContain(field);
    }
  });

  it('calls no provider adapter or sandbox refund simulation', () => {
    expect(refundServiceSource).not.toMatch(/payment-providers|provider-interface|refundPayment|sandbox/i);
    expect(refundServiceSource).not.toContain('createAdminClient');
  });

  it('locks authorize and reject routes to their governance RBAC actions', () => {
    expect(authorizeRoute).toContain("assertApiAuthorization(request, 'refund_authorize', 'refund_authorize')");
    expect(rejectRoute).toContain("assertApiAuthorization(request, 'refund_reject', 'refund_reject')");
  });
});

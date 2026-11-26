// NexCargo I-6.1 R-1 — HTTP settlement RBAC regression guards.
//
// These run the real POST /api/settlements handler against a stubbed session client and a
// stubbed settlement service, so the authorization decision executed here is the same one the
// route applies. evaluateRBAC is the real implementation from integration-wiring.
//
// What is proved: which actor may create, approve or execute through the HTTP surface, and that
// the three decisions are independent. The database boundary (078 execute_settlement) is not
// re-tested here; it remains the authoritative gate for ownership and contract state.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { NextRequest } from 'next/server';

const { executeMock, approveMock, createMock, sessionState, rpcAnswers } = vi.hoisted(() => ({
  executeMock: vi.fn(),
  approveMock: vi.fn(),
  createMock: vi.fn(),
  sessionState: { user: null as null | { id: string; email: string; user_metadata: Record<string, unknown> } },
  rpcAnswers: {} as Record<string, unknown>,
}));

vi.mock('@/lib/supabase/server', () => ({
  SESSION_COOKIE_OPTIONS: { path: '/', httpOnly: true, sameSite: 'lax', secure: true },
  createClient: vi.fn(async () => ({
    auth: { getUser: async () => ({ data: { user: sessionState.user }, error: null }) },
    rpc: async (name: string) => ({ data: rpcAnswers[name] ?? null, error: null }),
  })),
}));

vi.mock('@/infrastructure/database/supabase', () => ({
  createAdminClient: vi.fn(() => ({ from: () => ({}) })),
  createServerSupabaseClient: vi.fn(() => ({})),
}));

vi.mock('@/infrastructure/services/settlement-execution-service', () => ({
  SettlementExecutionService: class {
    execute = executeMock;
    approveRequest = approveMock;
    createRequest = createMock;
  },
}));

vi.mock('@/shared/events/handler-registry', () => ({
  getEventBus: () => ({ publish: async () => undefined }),
}));

import { POST } from '@/app/api/settlements/route';
import { evaluateRBAC } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';

const ORIGIN = 'https://app.nexcargo.example';
const SETTLEMENT_ID = '11111111-1111-4111-8111-111111111111';
const ESCROW_ID = '22222222-2222-4222-8222-222222222222';

const SHIPPER = { effective_user_role: null, effective_marketplace_role: 'SHIPPER', effective_operational_delegation: null };
const TRANSPORTER = { effective_user_role: null, effective_marketplace_role: 'TRANSPORTER', effective_operational_delegation: null };
const MODERATOR = { effective_user_role: 'MODERATOR', effective_marketplace_role: null, effective_operational_delegation: null };
const ADMIN = { effective_user_role: 'ADMIN', effective_marketplace_role: null, effective_operational_delegation: null };
const SUPER_ADMIN = { effective_user_role: 'SUPER_ADMIN', effective_marketplace_role: null, effective_operational_delegation: null };
const UNRESOLVED = { effective_user_role: null, effective_marketplace_role: null, effective_operational_delegation: null };

function req(path: string, body: unknown) {
  return new NextRequest(`${ORIGIN}${path}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });
}

const createReq = () =>
  req('/api/settlements', {
    escrowId: ESCROW_ID,
    triggerEvent: 'PICKUP_CONFIRMED',
    settlementType: 'FULL',
    settlementAmount: 100,
  });
const approveReq = () => req('/api/settlements?approve=true', { settlementId: SETTLEMENT_ID });
const executeReq = () => req('/api/settlements?execute=true', { settlementId: SETTLEMENT_ID });

beforeEach(() => {
  vi.clearAllMocks();
  sessionState.user = { id: 'user-1', email: 'user@nexcargo.example', user_metadata: {} };
  actAs(SHIPPER);
  createMock.mockResolvedValue({ success: true, settlementId: 's-1', message: 'created' });
  approveMock.mockResolvedValue({ success: true, message: 'approved', approvalStatus: 'APPROVED' });
  executeMock.mockResolvedValue({ success: true, action: 'settlement_executed', shipperId: 'shipper-1', message: 'executed' });
});

function actAs(roles: Record<string, unknown>) {
  for (const key of Object.keys(rpcAnswers)) delete rpcAnswers[key];
  Object.assign(rpcAnswers, roles);
}

describe('R-1: the RBAC matrix distinguishes the three settlement operations', () => {
  it.each(['SHIPPER', 'ADMIN', 'SUPER_ADMIN'])('permits %s to create', (role) => {
    expect(evaluateRBAC(role, 'settlement_create', 'create').permitted).toBe(true);
  });

  it.each(['TRANSPORTER', 'MODERATOR', 'DISPATCHER', 'DRIVER'])('denies %s creation', (role) => {
    expect(evaluateRBAC(role, 'settlement_create', 'create').permitted).toBe(false);
  });

  it('permits only SUPER_ADMIN to approve', () => {
    expect(evaluateRBAC('SUPER_ADMIN', 'settlement_approve', 'approve').permitted).toBe(true);
    for (const role of ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'DISPATCHER']) {
      expect(evaluateRBAC(role, 'settlement_approve', 'approve').permitted, role).toBe(false);
    }
  });

  it.each(['SHIPPER', 'ADMIN', 'SUPER_ADMIN'])('permits %s to execute', (role) => {
    expect(evaluateRBAC(role, 'settlement_execute', 'execute').permitted).toBe(true);
  });

  it.each(['TRANSPORTER', 'MODERATOR', 'DISPATCHER', 'DRIVER'])('denies %s execution', (role) => {
    expect(evaluateRBAC(role, 'settlement_execute', 'execute').permitted).toBe(false);
  });

  it('keeps the former coarse financial resource fail-closed', () => {
    expect(evaluateRBAC('ADMIN', 'financial', 'create').permitted).toBe(false);
    expect(evaluateRBAC('SUPER_ADMIN', 'financial', 'execute').permitted).toBe(false);
  });
});

describe('R-1: POST /api/settlements — creation', () => {
  it('answers 401 for an anonymous caller and never calls the service', async () => {
    sessionState.user = null;
    expect((await POST(createReq())).status).toBe(401);
    expect(createMock).not.toHaveBeenCalled();
  });

  it('answers 403 for a Transporter', async () => {
    actAs(TRANSPORTER);
    expect((await POST(createReq())).status).toBe(403);
    expect(createMock).not.toHaveBeenCalled();
  });

  it('answers 403 for a Moderator', async () => {
    actAs(MODERATOR);
    expect((await POST(createReq())).status).toBe(403);
    expect(createMock).not.toHaveBeenCalled();
  });

  it('answers 403 when no role resolves', async () => {
    actAs(UNRESOLVED);
    expect((await POST(createReq())).status).toBe(403);
    expect(createMock).not.toHaveBeenCalled();
  });

  it.each([['SHIPPER', SHIPPER], ['ADMIN', ADMIN], ['SUPER_ADMIN', SUPER_ADMIN]])(
    'answers 201 for %s and passes the session user to the service',
    async (_label, roles) => {
      actAs(roles as Record<string, unknown>);
      const response = await POST(createReq());
      expect(response.status).toBe(201);
      expect(createMock).toHaveBeenCalledOnce();
      expect(createMock.mock.calls[0][0].userId).toBe('user-1');
    },
  );
});

describe('R-1: POST /api/settlements — execution', () => {
  it('answers 403 for a Transporter and never executes', async () => {
    actAs(TRANSPORTER);
    expect((await POST(executeReq())).status).toBe(403);
    expect(executeMock).not.toHaveBeenCalled();
  });

  it('answers 403 for a Moderator and never executes', async () => {
    actAs(MODERATOR);
    expect((await POST(executeReq())).status).toBe(403);
    expect(executeMock).not.toHaveBeenCalled();
  });

  it.each([['SHIPPER', SHIPPER], ['ADMIN', ADMIN], ['SUPER_ADMIN', SUPER_ADMIN]])(
    'answers 200 for %s',
    async (_label, roles) => {
      actAs(roles as Record<string, unknown>);
      const response = await POST(executeReq());
      expect(response.status).toBe(200);
      expect(executeMock).toHaveBeenCalledOnce();
      expect(executeMock.mock.calls[0][0].userId).toBe('user-1');
    },
  );
});

describe('R-1: POST /api/settlements — approval', () => {
  it.each([['SHIPPER', SHIPPER], ['TRANSPORTER', TRANSPORTER], ['MODERATOR', MODERATOR], ['ADMIN', ADMIN]])(
    'answers 403 for %s and never approves',
    async (_label, roles) => {
      actAs(roles as Record<string, unknown>);
      expect((await POST(approveReq())).status).toBe(403);
      expect(approveMock).not.toHaveBeenCalled();
    },
  );

  it('answers 200 for SUPER_ADMIN', async () => {
    actAs(SUPER_ADMIN);
    const response = await POST(approveReq());
    expect(response.status).toBe(200);
    expect(approveMock).toHaveBeenCalledOnce();
  });
});

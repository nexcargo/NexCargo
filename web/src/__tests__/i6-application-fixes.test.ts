// NexCargo I-6.1 — STATIC regression guards for the application-layer fixes
// (F-04, F-05, F-06, F-08, F-10, F-11, F-12.3). Like the migration guard, this
// reads the artifacts from disk; it is not database or runtime verification.

import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const read = (relative: string) => readFileSync(resolve(process.cwd(), relative), 'utf8');

const orchestrator = read('src/modules/mod-003-tracking/application/services/tracking-orchestrator-service.ts');
const podService = read('src/modules/mod-003-tracking/application/services/pod-submission-service.ts');
const verifyRoute = read('src/app/api/tracking/[trackingId]/pod/[podId]/verify/route.ts');
const completeRoute = read('src/app/api/tracking/[trackingId]/complete/route.ts');
const settlementService = read('src/infrastructure/services/settlement-execution-service.ts');
const webhookRoute = read('src/app/api/webhooks/settlement/route.ts');
const stateMachine = read('src/modules/mod-002-booking/domain/services/contract-state-machine.ts');

describe('I-6.1 F-04/F-05 — contract completion ordering and reachability', () => {
  it('completes the contract before the tracking status RPC mutation', () => {
    const contractCall = orchestrator.indexOf('this.completeContractForTracking(record)');
    const trackingRpc = orchestrator.indexOf("supabase.rpc('atomic_tracking_status_update'");
    expect(contractCall).toBeGreaterThan(-1);
    expect(trackingRpc).toBeGreaterThan(contractCall);
  });

  it('skips the second tracking write when the atomic contract function handled it', () => {
    expect(orchestrator).toContain('if (contractHandledTracking) return;');
    expect(orchestrator).toContain("supabase.rpc('complete_contract_with_tracking'");
    expect(orchestrator).toContain("result.action === 'contract_completed'");
  });

  it('does not let POD verification implicitly complete the shipment', () => {
    expect(verifyRoute).not.toContain('completeAfterPODVVerification');
  });

  it('exposes an explicit completion endpoint that invokes the completion path', () => {
    expect(completeRoute).toContain('completeAfterPODVVerification');
    expect(completeRoute).toContain('assertApiAuthorization');
  });
});

describe('I-6.1 F-06 / R-2 — contractCompleted event emission', () => {
  it('emits the canonical MOD-002 contractCompleted event and re-dispatches the persisted event', () => {
    expect(orchestrator).toContain("eventType: 'contractCompleted'");
    expect(orchestrator).toContain("sourceModule: 'MOD-002'");
    expect(orchestrator).toContain("result.action === 'contract_completed'");
    // R-2: a persisted event is re-dispatched on an idempotent completion replay.
    expect(orchestrator).toContain("result.action === 'contract_already_completed' && persistedEventId !== undefined");
    expect(orchestrator).toContain('eventId: persistedEventId');
    expect(orchestrator).toContain('getEventBus().publish(emitter)');
  });
});

describe('I-6.1 F-08 — unqualified RPC convention', () => {
  it('calls the completion RPCs without a schema-qualified name', () => {
    expect(orchestrator).toContain("supabase.rpc('complete_contract_with_tracking'");
    expect(orchestrator).not.toContain("supabase.rpc('public.complete_contract");
    expect(podService).not.toContain("supabase.rpc('public.complete_contract");
  });
});

describe('I-6.1 F-10 — settlement service fails closed', () => {
  it('refuses execution when escrow or contract cannot be resolved', () => {
    expect(settlementService).toContain('if (escrowError || !escrowRow?.contract_id)');
    expect(settlementService).toContain('if (contractError || !contractRow)');
    expect(settlementService).toContain("if (contractRow.acceptance_status !== 'COMPLETED')");
  });
});

describe('I-6.1 F-11 — settlement webhook cannot execute money', () => {
  it('rejects unsigned requests and missing server secrets', () => {
    expect(webhookRoute).toContain('if (!expectedSignature || !WEBHOOK_SECRET) return false;');
    expect(webhookRoute).toContain('isTimestampFresh');
  });

  it('never PATCHes a settlement state directly; confirmation goes through the authoritative RPC', () => {
    expect(webhookRoute).not.toMatch(/body:\s*JSON\.stringify\(\{\s*approval_status:/);
    expect(webhookRoute).not.toMatch(/approval_status:\s*'EXECUTED'\s*\}\)/);
    expect(webhookRoute).toContain('confirm_settlement_via_webhook');
    expect(webhookRoute).toContain('ingestProviderWebhookEvent');
  });
});

describe('I-6.1 F-12.3 — contract lifecycle documentation', () => {
  it('states the direct ACTIVE -> COMPLETED transition instead of the contradictory one', () => {
    expect(stateMachine).toContain('ACTIVE → COMPLETED');
    expect(stateMachine).not.toContain('AMENDED | SUSPENDED | TERMINATED → COMPLETED');
  });
});

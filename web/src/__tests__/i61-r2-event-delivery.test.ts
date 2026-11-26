// NexCargo I-6.1 R-2 — Event delivery durability regression guard.
//
// Scope: the LA-authorized R-2 correction.
//   * migration 079 appends contractCompleted inside the completion transaction with a
//     deterministic RFC 4122 v5 event id and returns that id;
//   * the EventBus dispatches an event that append_platform_event reports as already
//     persisted, instead of dropping it;
//   * the tracking orchestrator publishes the persisted id and re-dispatches on an
//     idempotent completion replay.
//
// Migration assertions are STATIC INSPECTION of the artifact on disk (same convention as
// i6-contract-completion-migration.test.ts); live-catalog verification is recorded
// separately in the evidence. EventBus tests execute the real registry with a mocked
// service-role RPC boundary.

import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { EventClassification, EventCriticality } from '@/shared/types/enums';
import type { NexCargoEvent } from '../shared/events/event-types';
import { InMemoryEventEmitter } from '../shared/events/emitter';
import { EventHandlerRegistry, resetEventBus } from '../shared/events/handler-registry';

const mocks = vi.hoisted(() => ({ rpc: vi.fn() }));

vi.mock('@/infrastructure/database/supabase', () => ({
  createAdminClient: () => ({ rpc: mocks.rpc }),
}));

const EVENT_ID = 'ff9857ed-1360-5890-9a3f-d58d7de29e20';
const AGGREGATE_ID = '22222222-2222-4222-8222-222222222222';
const CORRELATION_ID = '33333333-3333-4333-8333-333333333333';

function makeEvent(overrides: Partial<NexCargoEvent> = {}): NexCargoEvent {
  return {
    event_id: EVENT_ID,
    event_type: 'contractCompleted',
    timestamp: '2026-11-26T10:00:00.000Z',
    source_module: 'MOD-002',
    aggregate_id: AGGREGATE_ID,
    aggregate_type: 'Contract',
    payload: { contract_id: AGGREGATE_ID },
    correlation_id: CORRELATION_ID,
    version: 2,
    classification: EventClassification.BUSINESS,
    criticality: EventCriticality.CRITICAL,
    ...overrides,
  };
}

function rpcCalls(fn: string) {
  return mocks.rpc.mock.calls.filter((c) => c[0] === fn).map((c) => c[1] as Record<string, unknown>);
}

let errorSpy: ReturnType<typeof vi.spyOn>;

beforeEach(() => {
  resetEventBus();
  mocks.rpc.mockReset();
  mocks.rpc.mockResolvedValue({ data: true, error: null });
  errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
});

afterEach(() => {
  errorSpy.mockRestore();
  resetEventBus();
});

describe('R-2 — EventBus dispatch-on-existing', () => {
  it('dispatches when the append reports the event is already persisted', async () => {
    mocks.rpc.mockImplementation(async (fn: string) => ({
      data: fn === 'append_platform_event' ? false : true,
      error: null,
    }));

    const handler = vi.fn(async () => {});
    const bus = new EventHandlerRegistry();
    bus.subscribe({ eventTypes: ['contractCompleted'], handler, consumerName: 'MOD-016.notifications' });

    await bus.publish(makeEvent());

    expect(handler).toHaveBeenCalledTimes(1);
    expect(rpcCalls('append_platform_event')).toHaveLength(1);
    expect(rpcCalls('record_event_consumption')[0]).toMatchObject({
      p_event_id: EVENT_ID,
      p_status: 'COMPLETED',
    });
  });

  it('does not append a second durable row for the same event id', async () => {
    let appended = false;
    mocks.rpc.mockImplementation(async (fn: string) => {
      if (fn !== 'append_platform_event') return { data: true, error: null };
      if (appended) return { data: false, error: null };
      appended = true;
      return { data: true, error: null };
    });

    const bus = new EventHandlerRegistry();
    await bus.publish(makeEvent());
    await bus.publish(makeEvent());

    const appendIds = rpcCalls('append_platform_event').map((c) => c.p_event_id);
    expect(appendIds).toEqual([EVENT_ID, EVENT_ID]);
  });

  it('records FAILED state when a consumer fails so bounded replay can recover it', async () => {
    const handler = vi.fn(async () => { throw new Error('downstream unavailable'); });
    const bus = new EventHandlerRegistry();
    bus.subscribe({ eventTypes: ['contractCompleted'], handler, consumerName: 'MOD-016.notifications' });

    await bus.publish(makeEvent());

    expect(handler).toHaveBeenCalledTimes(1);
    expect(rpcCalls('record_event_consumption')[0]).toMatchObject({
      p_status: 'FAILED',
      p_last_error: 'downstream unavailable',
    });
    expect(errorSpy).toHaveBeenCalled();
  });
});

describe('R-2 — deterministic event identity', () => {
  it('createEvent uses the database-supplied event id when present', () => {
    const event = InMemoryEventEmitter.createEvent({
      eventType: 'contractCompleted',
      sourceModule: 'MOD-002',
      aggregateId: AGGREGATE_ID,
      aggregateType: 'Contract',
      payload: {},
      classification: EventClassification.BUSINESS,
      criticality: EventCriticality.CRITICAL,
      eventId: EVENT_ID,
    });

    expect(event.event_id).toBe(EVENT_ID);
  });

  it('createEvent still generates a UUID when no id is supplied', () => {
    const event = InMemoryEventEmitter.createEvent({
      eventType: 'contractCompleted',
      sourceModule: 'MOD-002',
      aggregateId: AGGREGATE_ID,
      aggregateType: 'Contract',
      payload: {},
      classification: EventClassification.BUSINESS,
      criticality: EventCriticality.CRITICAL,
    });

    expect(event.event_id).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i);
  });
});

// ============================================================
// Migration 079 — static inspection of the artifact on disk
// ============================================================

const migration = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/079_i61_event_delivery_durability.sql'),
  'utf8',
);

function stripComments(sql: string): string {
  return sql.split('\n').filter((line) => !line.trim().startsWith('--')).join('\n');
}

const migrationSql = stripComments(migration);

describe('R-2 — migration 079 durable event intent', () => {
  it('keeps complete_contract SECURITY DEFINER with the pinned search_path', () => {
    expect(migrationSql).toContain('CREATE OR REPLACE FUNCTION public.complete_contract(');
    expect(migrationSql).toContain('SECURITY DEFINER');
    expect(migrationSql).toContain("SET search_path TO 'pg_catalog','public'");
  });

  it('derives a deterministic RFC 4122 v5 event id from the contract id', () => {
    expect(migrationSql).toContain('extensions.uuid_generate_v5(');
    expect(migrationSql).toContain("'nexcargo:contractCompleted:' || p_contract_id::text");
  });

  it('appends contractCompleted to the event store with the application envelope', () => {
    expect(migrationSql).toContain('INSERT INTO analytics_schema.event_store');
    expect(migrationSql).toContain("'contractCompleted'");
    expect(migrationSql).toContain("'MOD-002'");
    expect(migrationSql).toContain("'Contract'");
    expect(migrationSql).toContain("'BUSINESS'");
    expect(migrationSql).toContain("'CRITICAL'");
    expect(migrationSql).toContain("'contract_id', p_contract_id");
    expect(migrationSql).toContain("'booking_id', v_booking_row.id");
    expect(migrationSql).toContain("'tracking_id', v_tracking_row.id");
    expect(migrationSql).toContain("'pod_id', v_pod_row.id");
    expect(migrationSql).toContain("'completed_by', v_caller::text");
  });

  it('is idempotent on the event id', () => {
    expect(migrationSql).toMatch(/ON CONFLICT \(event_id\) DO NOTHING/);
  });

  it('writes the event after the contract UPDATE and before the success RETURN', () => {
    const update = migrationSql.indexOf("SET acceptance_status = 'COMPLETED'");
    const insert = migrationSql.indexOf('INSERT INTO analytics_schema.event_store');
    const successReturn = migrationSql.lastIndexOf("'action', 'contract_completed'");
    expect(update).toBeGreaterThan(-1);
    expect(insert).toBeGreaterThan(update);
    expect(successReturn).toBeGreaterThan(insert);
  });

  it('returns the persisted event id on both the transition and the idempotent replay', () => {
    const occurrences = migrationSql.match(/'event_id', v_event_id/g) ?? [];
    expect(occurrences).toHaveLength(2);
    expect(migrationSql).toContain("'action', 'contract_already_completed'");
  });

  it('preserves the 076 authorization boundary', () => {
    expect(migrationSql).toContain('REVOKE EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) FROM anon;');
    expect(migrationSql).toContain('REVOKE EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) FROM service_role;');
    expect(migrationSql).toContain('GRANT EXECUTE ON FUNCTION public.complete_contract(UUID, UUID) TO authenticated;');
  });

  it('does not enable a contractCompleted notification subscription', () => {
    expect(migrationSql).not.toContain('INCREMENT_1_EVENTS');
    expect(migrationSql).not.toContain('notification');
  });
});

describe('R-2 — orchestrator publishes the persisted event id', () => {
  const orchestrator = readFileSync(
    resolve(
      process.cwd(),
      'src/modules/mod-003-tracking/application/services/tracking-orchestrator-service.ts',
    ),
    'utf8',
  );

  it('passes the database event_id into the canonical event', () => {
    expect(orchestrator).toContain('eventId: persistedEventId');
    expect(orchestrator).toContain('const persistedEventId = typeof result.event_id');
  });

  it('re-dispatches on an idempotent completion replay', () => {
    expect(orchestrator).toContain("result.action === 'contract_already_completed' && persistedEventId !== undefined");
  });
});

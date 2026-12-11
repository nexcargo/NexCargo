// NexCargo I-8 Stage E - WP-7 (border/corridor) and WP-8 (remaining shipment
// management) tests.
//
// EVIDENCE CLASS:
// - Migration assertions are static: they pin the advisory/audit model, the
//   authorization functions, the idempotency ledgers and the explicit absence of
//   customs execution, automatic bookings and second lifecycles.
// - Service assertions use mocked repositories and prove the structural
//   validations that precede a database write.

import { describe, it, expect, vi, beforeEach } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const h = vi.hoisted(() => ({
  listRegions: vi.fn(),
  listCorridors: vi.fn(),
  listBorderEvents: vi.fn(),
  listBorderDecisions: vi.fn(),
  listComplianceChecks: vi.fn(),
  assignCorridor: vi.fn(),
  recordBorderStatus: vi.fn(),
  recordComplianceCheck: vi.fn(),
  listAmendments: vi.fn(),
  proposeAmendment: vi.fn(),
  decideAmendment: vi.fn(),
  listRecurring: vi.fn(),
  listRecurringGenerations: vi.fn(),
  createRecurring: vi.fn(),
  generateRecurring: vi.fn(),
  openNegotiation: vi.fn(),
  listNegotiations: vi.fn(),
  submitOffer: vi.fn(),
  decideOffer: vi.fn(),
}));

vi.mock('@/modules/mod-009-regional/infrastructure/repositories/regional-reference-repository', () => ({
  RegionalReferenceRepository: class {
    listRegions = h.listRegions;
    listCorridors = h.listCorridors;
    listBorderEvents = h.listBorderEvents;
    listBorderDecisions = h.listBorderDecisions;
    listComplianceChecks = h.listComplianceChecks;
    assignCorridor = h.assignCorridor;
    recordBorderStatus = h.recordBorderStatus;
    recordComplianceCheck = h.recordComplianceCheck;
  },
}));

vi.mock('@/modules/mod-002-booking/infrastructure/repositories/shipment-management-repository', () => ({
  ShipmentManagementRepository: class {
    listAmendments = h.listAmendments;
    proposeAmendment = h.proposeAmendment;
    decideAmendment = h.decideAmendment;
    listRecurring = h.listRecurring;
    listRecurringGenerations = h.listRecurringGenerations;
    createRecurring = h.createRecurring;
    generateRecurring = h.generateRecurring;
    openNegotiation = h.openNegotiation;
    listNegotiations = h.listNegotiations;
    submitOffer = h.submitOffer;
    decideOffer = h.decideOffer;
  },
}));

import { RegionalOperationsService } from '@/modules/mod-009-regional/application/services/regional-operations-service';
import { ShipmentManagementService } from '@/modules/mod-002-booking/application/services/shipment-management-service';

const wp7 = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/111_i8_wp7_border_corridor_runtime.sql'),
  'utf8',
);
const wp8 = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/112_i8_wp8_shipment_management.sql'),
  'utf8',
);
const stageEContainment = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/113_i8_stage_e_function_privilege_containment.sql'),
  'utf8',
);

beforeEach(() => {
  for (const fn of Object.values(h)) fn.mockReset();
});

describe('I-8 WP-7 - migration', () => {
  it('grants bounded read access to the existing MOD-009 reference tables', () => {
    expect(wp7).toContain('grant select on logistics_schema.regions to authenticated');
    expect(wp7).toContain('grant select on logistics_schema.logistics_corridors to authenticated');
  });

  it('records border observations without executing customs or legal clearance', () => {
    expect(wp7).toContain('validation_status');
    expect(wp7).toContain('clearance_status');
    expect(wp7).toContain('border_transition_decisions');
    expect(wp7).toContain('log_border_event_decision');
    expect(wp7.toLowerCase()).not.toContain('customs_clearance_executed');
    expect(wp7.toLowerCase()).not.toContain('government_api');
    expect(wp7.toLowerCase()).not.toContain('osbp_call');
  });

  it('keeps GPS/geofence as the crossing detector and never fabricates an event', () => {
    expect(wp7).toContain('set_border_event_context');
    expect(wp7).toContain('event_source');
    expect(wp7).not.toContain('insert into logistics_schema.border_crossing_events');
    expect(wp7).toContain("'GPS', 'MANUAL', 'OSBP_INTEGRATION'");
  });

  it('enforces driver/transporter/governance authority for border observations', () => {
    expect(wp7).toContain('asset_assignments');
    expect(wp7).toContain('d.platform_user_id = v_uid');
    expect(wp7).toContain("aa.status in ('PLANNED', 'ACTIVE')");
    expect(wp7).toContain("pr.role in ('MODERATOR', 'ADMIN', 'SUPER_ADMIN')");
  });

  it('treats compliance checks as advisory evidence, not approvals', () => {
    expect(wp7).toContain('shipment_compliance_checks');
    expect(wp7).toContain('advisory');
    expect(wp7).toContain("status in ('PENDING', 'PASSED', 'FAILED', 'FLAGGED')");
  });
});

describe('I-8 WP-8 - migration', () => {
  it('versions amendments without rewriting signed terms', () => {
    expect(wp8).toContain('contract_amendments');
    expect(wp8).toContain('version_link');
    expect(wp8).toContain('version = coalesce(version, 1) + 1');
    expect(wp8).toContain('AMENDMENT_ALREADY_DECIDED');
    expect(wp8).not.toMatch(/update logistics_schema\.contracts\s+set\s+base_amount/i);
  });

  it('bounds recurring generation idempotently per schedule and period', () => {
    expect(wp8).toContain('recurring_contracts');
    expect(wp8).toContain('recurring_contract_generations');
    expect(wp8).toContain('uq_recurring_generation_period');
    expect(wp8).toContain('PERIOD_ALREADY_GENERATED');
  });

  it('keeps negotiation pre-booking and free of automatic booking creation', () => {
    expect(wp8).toContain('negotiation_threads');
    expect(wp8).toContain('negotiation_offers');
    expect(wp8).toContain('AWAITING_COUNTERPARTY');
    expect(wp8).not.toContain('confirm_booking_with_contract');
    expect(wp8).not.toMatch(/insert into logistics_schema\.bookings/i);
  });

  it('reconciles executed contracts that missed the tracking handoff', () => {
    expect(wp8).toContain("c.acceptance_status = 'ACTIVE'");
    expect(wp8).toContain("c.digital_signature_status = 'EXECUTED'");
    expect(wp8).toContain('WP8_EXECUTED_CONTRACT_RECONCILIATION');
    expect(wp8).toContain('not exists');
  });
});

describe('I-8 Stage E - function privilege containment', () => {
  it('revokes anon EXECUTE from every Stage E SECURITY DEFINER function', () => {
    for (const fn of [
      'assign_shipment_corridor',
      'record_border_transition_status',
      'record_shipment_compliance_check',
      'propose_contract_amendment',
      'decide_contract_amendment',
      'create_recurring_contract',
      'generate_recurring_listing',
      'open_negotiation',
      'submit_negotiation_offer',
      'decide_negotiation_offer',
    ]) {
      expect(stageEContainment).toContain(`function public.${fn}(`);
    }
    expect(stageEContainment.match(/from anon;/g)).toHaveLength(10);
    expect(stageEContainment).not.toMatch(/grant\s+execute.*to\s+anon/i);
  });
});

describe('I-8 WP-7 - regional operations service', () => {
  it('rejects an unsupported corridor assignment method before any write', async () => {
    await expect(
      new RegionalOperationsService().assignCorridor('shipment-1', 'corridor-1', 'AUTOMATIC_ROUTING'),
    ).rejects.toThrow('INVALID_METHOD');
    expect(h.assignCorridor).not.toHaveBeenCalled();
  });

  it('accepts a user-confirmed corridor assignment', async () => {
    h.assignCorridor.mockResolvedValue({ shipmentId: 'shipment-1' });
    const result = await new RegionalOperationsService().assignCorridor('shipment-1', 'corridor-1', 'USER_CONFIRMED');
    expect(h.assignCorridor).toHaveBeenCalledWith('shipment-1', 'corridor-1', 'USER_CONFIRMED');
    expect(result).toEqual({ shipmentId: 'shipment-1' });
  });

  it('rejects an invalid border validation status', async () => {
    await expect(
      new RegionalOperationsService().recordBorderStatus({ borderEventId: 'e1', validationStatus: 'APPROVED' }),
    ).rejects.toThrow('INVALID_VALIDATION_STATUS');
    expect(h.recordBorderStatus).not.toHaveBeenCalled();
  });

  it('groups border decisions under their event and exposes the corridor', async () => {
    h.listComplianceChecks.mockResolvedValue([]);
    h.listBorderEvents.mockResolvedValue([
      { id: 'be-1', corridorId: 'c-1', borderEventId: 'B-1' },
      { id: 'be-2', corridorId: undefined, borderEventId: 'B-2' },
    ]);
    h.listBorderDecisions.mockResolvedValue([
      { id: 'd-1', borderEventId: 'be-1', fieldName: 'clearance_status' },
    ]);

    const context = await new RegionalOperationsService().getShipmentRegionalContext('s-1', 't-1');
    expect(context.corridorId).toBe('c-1');
    expect(context.borderEvents[0].decisions).toHaveLength(1);
    expect(context.borderEvents[1].decisions).toHaveLength(0);
  });

  it('rejects an unsupported compliance check type', async () => {
    await expect(
      new RegionalOperationsService().recordComplianceCheck({
        shipmentId: 's-1',
        checkpointType: 'TRAFFIC_FINE',
        status: 'PASSED',
      }),
    ).rejects.toThrow('INVALID_CHECKPOINT_TYPE');
  });
});

describe('I-8 WP-8 - shipment management service', () => {
  it('rejects an unsupported amendment change type', async () => {
    await expect(
      new ShipmentManagementService().proposeAmendment('contract-1', 'FREE_TEXT', {}),
    ).rejects.toThrow('INVALID_CHANGE_TYPE');
    expect(h.proposeAmendment).not.toHaveBeenCalled();
  });

  it('forwards an approved amendment decision', async () => {
    h.decideAmendment.mockResolvedValue({ approvalStatus: 'APPROVED' });
    await new ShipmentManagementService().decideAmendment('a-1', 'APPROVED', 'ok');
    expect(h.decideAmendment).toHaveBeenCalledWith('a-1', 'APPROVED', 'ok');
  });

  it('rejects a recurring template that omits required shipment fields', async () => {
    await expect(
      new ShipmentManagementService().createRecurring({
        parentContractId: 'c-1',
        frequency: 'WEEKLY',
        intervalCount: 1,
        startAt: '2026-12-10T08:00:00.000Z',
        listingTemplate: { origin_address: 'Harare' },
      }),
    ).rejects.toThrow('INVALID_LISTING_TEMPLATE');
    expect(h.createRecurring).not.toHaveBeenCalled();
  });

  it('rejects an unsupported recurring frequency', async () => {
    await expect(
      new ShipmentManagementService().createRecurring({
        parentContractId: 'c-1',
        frequency: 'HOURLY',
        intervalCount: 1,
        startAt: '2026-12-10T08:00:00.000Z',
        listingTemplate: {
          origin_address: 'Harare',
          destination_address: 'Beira',
          cargo_type: 'GENERAL',
          weight_kg: 100,
        },
      }),
    ).rejects.toThrow('INVALID_FREQUENCY');
  });

  it('rejects a non-positive offer price', async () => {
    await expect(
      new ShipmentManagementService().submitOffer({ negotiationId: 'n-1', price: 0 }),
    ).rejects.toThrow('INVALID_PRICE');
    expect(h.submitOffer).not.toHaveBeenCalled();
  });

  it('rejects an offer decision that is neither accepted nor rejected', async () => {
    await expect(
      new ShipmentManagementService().decideOffer('n-1', 'o-1', 'COUNTER'),
    ).rejects.toThrow('INVALID_DECISION');
  });
});

// NexCargo I-8 Stage D - WP-6 logistics operations/shipments tests.
//
// EVIDENCE CLASS:
// - Migration tests are static: they pin canonical linkage, uniqueness, the
//   tracking-derived lifecycle, party RLS and the absence of financial scope.
// - Service tests use a mocked repository and prove the explicit Transporter
//   ownership assertion and filter pass-through.

import { describe, it, expect, vi, beforeEach } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const h = vi.hoisted(() => ({
  list: vi.fn(),
  getById: vi.fn(),
  getByTrackingId: vi.fn(),
}));

vi.mock('@/modules/mod-003-tracking/infrastructure/repositories/shipment-repository', () => ({
  ShipmentRepository: class {
    list = h.list;
    getById = h.getById;
    getByTrackingId = h.getByTrackingId;
  },
}));

import { LogisticsOperationsService } from '@/modules/mod-003-tracking/application/services/logistics-operations-service';

const SHIPMENT = {
  id: 'shipment-1',
  bookingId: 'booking-1',
  contractId: 'contract-1',
  trackingId: 'tracking-1',
  shipperId: 'shipper-1',
  transporterId: 'transporter-1',
  status: 'IN_TRANSIT',
  pickupLocation: 'Harare',
  deliveryLocation: 'Beira',
  createdAt: '2026-12-09T10:00:00.000Z',
  updatedAt: '2026-12-09T10:00:00.000Z',
};

const sql = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/109_i8_wp6_logistics_shipments.sql'),
  'utf8',
);

beforeEach(() => {
  h.list.mockReset();
  h.getById.mockReset();
  h.getByTrackingId.mockReset();
});

describe('I-8 WP-6 - canonical shipment migration', () => {
  it('links one shipment to one booking, contract and authoritative tracking record', () => {
    expect(sql).toContain('booking_id uuid');
    expect(sql).toContain('shipment_tracking_id uuid');
    expect(sql).toContain('uq_shipments_booking');
    expect(sql).toContain('uq_shipments_contract');
    expect(sql).toContain('uq_shipments_tracking');
    expect(sql).toContain('shipments_booking_id_fkey');
    expect(sql).toContain('shipments_shipment_tracking_id_fkey');
  });

  it('materialises status from the MOD-003 tracking record instead of a second state machine', () => {
    expect(sql).toContain('trg_shipment_from_tracking');
    expect(sql).toContain('trg_shipment_sync_status');
    expect(sql).toContain("after update of status on logistics_schema.shipment_tracking_records");
    expect(sql).toContain('where shipment_tracking_id = new.id');
    expect(sql).toContain("'CANCELLED'");
  });

  it('enforces party visibility and Transporter ownership at the database', () => {
    expect(sql).toContain('grant select on logistics_schema.shipments to authenticated');
    expect(sql).toContain('Shipments shipper read');
    expect(sql).toContain('Shipments transporter read');
    expect(sql).toContain('shipper_id = auth.uid()');
    expect(sql).toContain('transporter_id = auth.uid()');
    expect(sql).toContain('Shipments governance read');
  });

  it('does not expose financial, settlement or negotiation scope', () => {
    const lower = sql.replace(/--.*$/gm, '').toLowerCase();
    expect(lower).not.toContain('escrow');
    expect(lower).not.toContain('settlement');
    expect(lower).not.toContain('payout');
    expect(lower).not.toContain('amendment');
    expect(lower).not.toContain('recurring');
  });
});

describe('I-8 WP-6 - logistics operations service', () => {
  it('passes filters to the RLS-scoped repository', async () => {
    h.list.mockResolvedValue([SHIPMENT]);
    const result = await new LogisticsOperationsService().listShipments({ status: 'IN_TRANSIT', limit: 10 });
    expect(h.list).toHaveBeenCalledWith({ status: 'IN_TRANSIT', limit: 10 });
    expect(result).toEqual([SHIPMENT]);
  });

  it('returns a shipment only to its own Transporter', async () => {
    h.getById.mockResolvedValue(SHIPMENT);
    const service = new LogisticsOperationsService();

    expect(await service.getShipmentForTransporter('shipment-1', 'transporter-1')).toEqual(SHIPMENT);
    expect(await service.getShipmentForTransporter('shipment-1', 'another-transporter')).toBeNull();
  });

  it('returns null for a shipment the caller cannot see', async () => {
    h.getById.mockResolvedValue(null);
    expect(await new LogisticsOperationsService().getShipment('missing')).toBeNull();
  });
});

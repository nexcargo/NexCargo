// NexCargo I-8 Stage D - WP-6 shipment read repository.
//
// `logistics_schema.shipments` is the canonical logistics operations record. It is
// created and kept in step with the authoritative MOD-003 tracking record by database
// triggers (migration 109), so this repository never writes status: the tracking state
// machine remains the only lifecycle authority.
//
// Reads run under the caller's own session. RLS admits only the booking's shipper,
// the booking's transporter, a delegated operational reader and governance roles, so
// no ownership predicate is duplicated here and no service-role client is used.

import { createClient } from '@/lib/supabase/server';

interface ShipmentRow {
  id: string;
  booking_id: string | null;
  contract_id: string | null;
  shipment_tracking_id: string | null;
  shipper_id: string | null;
  transporter_id: string | null;
  status: string;
  corridor_id: string | null;
  pickup_location: string | null;
  delivery_location: string | null;
  estimated_arrival: string | null;
  actual_arrival: string | null;
  completed_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface ShipmentApiShape {
  id: string;
  bookingId: string | undefined;
  contractId: string | undefined;
  trackingId: string | undefined;
  shipperId: string | undefined;
  transporterId: string | undefined;
  status: string;
  corridorId: string | undefined;
  pickupLocation: string;
  deliveryLocation: string;
  estimatedArrival: string | undefined;
  actualArrival: string | undefined;
  completedAt: string | undefined;
  createdAt: string;
  updatedAt: string;
}

export interface ShipmentFilters {
  status?: string;
  bookingId?: string;
  transporterId?: string;
  shipperId?: string;
  limit?: number;
  offset?: number;
}

export class ShipmentRepository {
  private readonly schema = 'logistics_schema';
  private readonly table = 'shipments';

  async list(filters: ShipmentFilters = {}): Promise<ShipmentApiShape[]> {
    const supabase = await createClient();
    const limit = Math.min(Math.max(filters.limit ?? 50, 1), 200);
    const offset = Math.max(filters.offset ?? 0, 0);

    let query = supabase
      .schema(this.schema).from(this.table)
      .select('*')
      .eq('is_deleted', false)
      .order('created_at', { ascending: false })
      .range(offset, offset + limit - 1);

    if (filters.status) query = query.eq('status', filters.status);
    if (filters.bookingId) query = query.eq('booking_id', filters.bookingId);
    if (filters.transporterId) query = query.eq('transporter_id', filters.transporterId);
    if (filters.shipperId) query = query.eq('shipper_id', filters.shipperId);

    const result = await query;
    if (result.error) {
      throw new Error(`Failed to list shipments: ${result.error.message}`);
    }

    return Array.isArray(result.data)
      ? (result.data as ShipmentRow[]).map((row) => this.toApiShape(row))
      : [];
  }

  async getById(id: string): Promise<ShipmentApiShape | null> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .select('*')
      .eq('id', id)
      .eq('is_deleted', false)
      .maybeSingle();

    if (result.error && !result.data) {
      throw new Error(`Failed to get shipment: ${result.error.message}`);
    }
    return result.data ? this.toApiShape(result.data as ShipmentRow) : null;
  }

  async getByTrackingId(trackingId: string): Promise<ShipmentApiShape | null> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .select('*')
      .eq('shipment_tracking_id', trackingId)
      .eq('is_deleted', false)
      .maybeSingle();

    if (result.error && !result.data) {
      throw new Error(`Failed to get shipment by tracking id: ${result.error.message}`);
    }
    return result.data ? this.toApiShape(result.data as ShipmentRow) : null;
  }

  async getByBookingId(bookingId: string): Promise<ShipmentApiShape | null> {
    const supabase = await createClient();
    const result = await supabase
      .schema(this.schema).from(this.table)
      .select('*')
      .eq('booking_id', bookingId)
      .eq('is_deleted', false)
      .maybeSingle();

    if (result.error && !result.data) {
      throw new Error(`Failed to get shipment by booking id: ${result.error.message}`);
    }
    return result.data ? this.toApiShape(result.data as ShipmentRow) : null;
  }

  private toApiShape(row: ShipmentRow): ShipmentApiShape {
    return {
      id: row.id,
      bookingId: row.booking_id ?? undefined,
      contractId: row.contract_id ?? undefined,
      trackingId: row.shipment_tracking_id ?? undefined,
      shipperId: row.shipper_id ?? undefined,
      transporterId: row.transporter_id ?? undefined,
      status: row.status,
      corridorId: row.corridor_id ?? undefined,
      pickupLocation: row.pickup_location ?? '',
      deliveryLocation: row.delivery_location ?? '',
      estimatedArrival: row.estimated_arrival ?? undefined,
      actualArrival: row.actual_arrival ?? undefined,
      completedAt: row.completed_at ?? undefined,
      createdAt: row.created_at,
      updatedAt: row.updated_at,
    };
  }
}

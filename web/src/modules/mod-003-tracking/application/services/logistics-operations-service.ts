// NexCargo I-8 Stage D - WP-6 logistics operations service.
//
// Thin application boundary over ShipmentRepository. Database RLS already scopes
// every row to the caller; the only extra check here is the explicit Transporter
// ownership assertion used by the Transporter UI, which must not render a shipment
// whose transporter_id is another account even if a future policy changed.

import { ShipmentRepository, type ShipmentApiShape, type ShipmentFilters } from '../../infrastructure/repositories/shipment-repository';

export class LogisticsOperationsService {
  private readonly shipments = new ShipmentRepository();

  listShipments(filters: ShipmentFilters = {}): Promise<ShipmentApiShape[]> {
    return this.shipments.list(filters);
  }

  getShipment(id: string): Promise<ShipmentApiShape | null> {
    return this.shipments.getById(id);
  }

  getShipmentByTrackingId(trackingId: string): Promise<ShipmentApiShape | null> {
    return this.shipments.getByTrackingId(trackingId);
  }

  async getShipmentForTransporter(id: string, transporterId: string): Promise<ShipmentApiShape | null> {
    const shipment = await this.shipments.getById(id);
    if (!shipment || shipment.transporterId !== transporterId) {
      return null;
    }
    return shipment;
  }
}

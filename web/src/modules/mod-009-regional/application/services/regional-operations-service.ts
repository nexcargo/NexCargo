// NexCargo I-8 Stage E - WP-7 regional / border operations application service.
//
// This service is the thin application boundary over RegionalReferenceRepository.
// It adds the MOD-009 structural validations that must hold before a write is sent
// to the database, but it never makes a legal or customs determination. The
// SECURITY DEFINER functions in migration 111 remain the authorization boundary;
// RLS remains the read boundary.
//
// NO LEGAL EXECUTION: a recorded validation/clearance observation is evidence only.
// Nothing here calls a government system, approves a customs declaration, or
// changes the MOD-003 tracking lifecycle.

import {
  ClearanceStatus,
  ComplianceCheckpointType,
  CorridorAssignmentMethod,
  ValidationStatus,
} from '../../domain/enums';
import {
  RegionalReferenceRepository,
  type BorderDecisionApiShape,
  type BorderEventApiShape,
  type ComplianceCheckApiShape,
  type CorridorApiShape,
  type RegionApiShape,
} from '../../infrastructure/repositories/regional-reference-repository';

export interface BorderEventDetail {
  event: BorderEventApiShape;
  decisions: BorderDecisionApiShape[];
}

export interface ShipmentRegionalContext {
  corridorId: string | undefined;
  borderEvents: BorderEventDetail[];
  complianceChecks: ComplianceCheckApiShape[];
}

export class RegionalOperationsService {
  private readonly repository = new RegionalReferenceRepository();

  listRegions(): Promise<RegionApiShape[]> {
    return this.repository.listRegions();
  }

  listCorridors(): Promise<CorridorApiShape[]> {
    return this.repository.listCorridors();
  }

  async getShipmentRegionalContext(
    shipmentId: string,
    trackingId: string | undefined,
  ): Promise<ShipmentRegionalContext> {
    const [complianceChecks, borderEvents] = await Promise.all([
      this.repository.listComplianceChecks(shipmentId),
      trackingId ? this.repository.listBorderEvents(trackingId) : Promise.resolve([]),
    ]);

    const decisions = await this.repository.listBorderDecisions(borderEvents.map((event) => event.id));
    const decisionsByEvent = new Map<string, BorderDecisionApiShape[]>();
    for (const decision of decisions) {
      const list = decisionsByEvent.get(decision.borderEventId) ?? [];
      list.push(decision);
      decisionsByEvent.set(decision.borderEventId, list);
    }

    return {
      corridorId: borderEvents.find((event) => event.corridorId)?.corridorId,
      borderEvents: borderEvents.map((event) => ({
        event,
        decisions: decisionsByEvent.get(event.id) ?? [],
      })),
      complianceChecks,
    };
  }

  async assignCorridor(shipmentId: string, corridorId: string, method: string): Promise<Record<string, unknown>> {
    if (!shipmentId || !corridorId) {
      throw new Error('INVALID_ARGUMENT: shipment and corridor are required');
    }
    if (!Object.values(CorridorAssignmentMethod).includes(method as CorridorAssignmentMethod)) {
      throw new Error('INVALID_METHOD: unsupported corridor assignment method');
    }
    return this.repository.assignCorridor(shipmentId, corridorId, method);
  }

  async recordBorderStatus(input: {
    borderEventId: string;
    validationStatus?: string;
    clearanceStatus?: string;
    delayMinutes?: number;
    fromRegionId?: string;
    toRegionId?: string;
    notes?: string;
  }): Promise<Record<string, unknown>> {
    if (!input.borderEventId) {
      throw new Error('INVALID_ARGUMENT: border event is required');
    }
    if (
      input.validationStatus !== undefined &&
      !Object.values(ValidationStatus).includes(input.validationStatus as ValidationStatus)
    ) {
      throw new Error('INVALID_VALIDATION_STATUS');
    }
    if (
      input.clearanceStatus !== undefined &&
      !Object.values(ClearanceStatus).includes(input.clearanceStatus as ClearanceStatus)
    ) {
      throw new Error('INVALID_CLEARANCE_STATUS');
    }
    if (input.delayMinutes !== undefined && (!Number.isInteger(input.delayMinutes) || input.delayMinutes < 0)) {
      throw new Error('INVALID_DELAY_MINUTES');
    }
    if (input.fromRegionId && input.toRegionId && input.fromRegionId === input.toRegionId) {
      throw new Error('FROM_TO_REGIONS_DISTINCT');
    }
    return this.repository.recordBorderStatus(input);
  }

  async recordComplianceCheck(input: {
    shipmentId: string;
    checkpointType: string;
    status: string;
    requiredDocuments?: string[];
    findings?: Record<string, unknown>;
    notes?: string;
  }): Promise<Record<string, unknown>> {
    if (!input.shipmentId) {
      throw new Error('INVALID_ARGUMENT: shipment is required');
    }
    if (
      !Object.values(ComplianceCheckpointType).includes(input.checkpointType as ComplianceCheckpointType)
    ) {
      throw new Error('INVALID_CHECKPOINT_TYPE');
    }
    if (!['PENDING', 'PASSED', 'FAILED', 'FLAGGED'].includes(input.status)) {
      throw new Error('INVALID_COMPLIANCE_STATUS');
    }
    return this.repository.recordComplianceCheck(input);
  }
}

// NexCargo I-8 Stage E - WP-8 remaining shipment management application service.
//
// Structural validation only. Authority (party ownership, counterparty consent,
// lifecycle eligibility and idempotency) is enforced by the SECURITY DEFINER
// functions in migration 112 and by RLS. This service never creates a booking or a
// shipment and never rewrites signed contract terms.

import { ChangeType, NegotiationStatus } from '../../domain/enums';
import {
  ShipmentManagementRepository,
  type ContractAmendmentApiShape,
  type NegotiationThreadApiShape,
  type RecurringContractApiShape,
  type RecurringGenerationApiShape,
} from '../../infrastructure/repositories/shipment-management-repository';

const RECURRING_FREQUENCIES = ['DAILY', 'WEEKLY', 'MONTHLY'];
const REQUIRED_TEMPLATE_FIELDS = ['origin_address', 'destination_address', 'cargo_type', 'weight_kg'];

export class ShipmentManagementService {
  private readonly repository = new ShipmentManagementRepository();

  listAmendments(contractId: string): Promise<ContractAmendmentApiShape[]> {
    return this.repository.listAmendments(contractId);
  }

  async proposeAmendment(
    contractId: string,
    changeType: string,
    changePayload: Record<string, unknown>,
  ): Promise<Record<string, unknown>> {
    if (!contractId) throw new Error('INVALID_ARGUMENT: contract is required');
    if (!Object.values(ChangeType).includes(changeType as ChangeType)) {
      throw new Error('INVALID_CHANGE_TYPE');
    }
    if (!changePayload || typeof changePayload !== 'object' || Array.isArray(changePayload)) {
      throw new Error('INVALID_CHANGE_PAYLOAD');
    }
    return this.repository.proposeAmendment(contractId, changeType, changePayload);
  }

  async decideAmendment(
    amendmentId: string,
    decision: string,
    notes?: string,
  ): Promise<Record<string, unknown>> {
    if (!amendmentId) throw new Error('INVALID_ARGUMENT: amendment is required');
    if (!['APPROVED', 'REJECTED'].includes(decision)) {
      throw new Error('INVALID_DECISION');
    }
    return this.repository.decideAmendment(amendmentId, decision, notes);
  }

  listRecurring(contractId: string): Promise<RecurringContractApiShape[]> {
    return this.repository.listRecurring(contractId);
  }

  listRecurringGenerations(recurringId: string): Promise<RecurringGenerationApiShape[]> {
    return this.repository.listRecurringGenerations(recurringId);
  }

  async createRecurring(input: {
    parentContractId: string;
    frequency: string;
    intervalCount: number;
    startAt: string;
    listingTemplate: Record<string, unknown>;
    trackingObligation?: Record<string, unknown>;
  }): Promise<Record<string, unknown>> {
    if (!input.parentContractId) throw new Error('INVALID_ARGUMENT: parent contract is required');
    if (!RECURRING_FREQUENCIES.includes(input.frequency)) throw new Error('INVALID_FREQUENCY');
    if (!Number.isInteger(input.intervalCount) || input.intervalCount <= 0) {
      throw new Error('INVALID_INTERVAL');
    }
    if (!input.startAt || Number.isNaN(Date.parse(input.startAt))) {
      throw new Error('INVALID_START_AT');
    }
    for (const field of REQUIRED_TEMPLATE_FIELDS) {
      if (!(field in input.listingTemplate)) {
        throw new Error(`INVALID_LISTING_TEMPLATE: ${field} is required`);
      }
    }
    return this.repository.createRecurring(input);
  }

  async generateRecurring(recurringId: string, periodKey?: string): Promise<Record<string, unknown>> {
    if (!recurringId) throw new Error('INVALID_ARGUMENT: recurring schedule is required');
    return this.repository.generateRecurring(recurringId, periodKey);
  }

  async openNegotiation(
    listingId: string,
    transporterId: string,
    expiryTimestamp?: string,
  ): Promise<Record<string, unknown>> {
    if (!listingId || !transporterId) {
      throw new Error('INVALID_ARGUMENT: listing and transporter are required');
    }
    return this.repository.openNegotiation(listingId, transporterId, expiryTimestamp);
  }

  listNegotiations(listingId?: string): Promise<NegotiationThreadApiShape[]> {
    return this.repository.listNegotiations(listingId);
  }

  async submitOffer(input: {
    negotiationId: string;
    price: number;
    windows?: Record<string, unknown>;
    specialHandling?: string[];
    waitingTimeFee?: number;
    additionalServices?: string[];
    expiryTimestamp?: string;
  }): Promise<Record<string, unknown>> {
    if (!input.negotiationId) throw new Error('INVALID_ARGUMENT: negotiation is required');
    if (!Number.isFinite(input.price) || input.price <= 0) {
      throw new Error('INVALID_PRICE');
    }
    return this.repository.submitOffer(input);
  }

  async decideOffer(
    negotiationId: string,
    offerId: string,
    decision: string,
  ): Promise<Record<string, unknown>> {
    if (!negotiationId || !offerId) {
      throw new Error('INVALID_ARGUMENT: negotiation and offer are required');
    }
    if (![NegotiationStatus.ACCEPTED, NegotiationStatus.REJECTED].includes(decision as NegotiationStatus)) {
      throw new Error('INVALID_DECISION');
    }
    return this.repository.decideOffer(negotiationId, offerId, decision);
  }
}

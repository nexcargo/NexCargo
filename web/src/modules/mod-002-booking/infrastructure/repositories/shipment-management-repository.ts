// NexCargo I-8 Stage E - WP-8 remaining shipment management repository.
//
// Reads run under the caller's session; RLS on the new logistics tables is the
// visibility boundary. Every write is a SECURITY DEFINER function created by
// migration 112, so ownership, counterparty consent and lifecycle are decided in
// the database rather than trusted from the request.
//
// This repository never mutates a signed contract's terms, never creates a booking
// and never creates a second tracking lifecycle. Recurring generation produces an
// independent child listing; the normal MOD-001/MOD-002 flow remains the booking
// authority.

import { createClient } from '@/lib/supabase/server';

export interface ContractAmendmentApiShape {
  id: string;
  amendmentId: string;
  contractId: string;
  proposedBy: string;
  changeType: string;
  changePayload: Record<string, unknown>;
  approvalStatus: string;
  versionLink: number | undefined;
  reviewedBy: string | undefined;
  reviewedAt: string | undefined;
  decisionNotes: string | undefined;
  createdAt: string;
}

export interface RecurringContractApiShape {
  id: string;
  recurringId: string;
  parentContractId: string;
  shipperId: string;
  transporterId: string;
  frequency: string;
  intervalCount: number;
  startAt: string;
  nextGenerationAt: string;
  lastGeneratedAt: string | undefined;
  status: string;
  listingTemplate: Record<string, unknown>;
  trackingObligation: Record<string, unknown>;
}

export interface RecurringGenerationApiShape {
  id: string;
  recurringContractId: string;
  periodKey: string;
  childListingId: string;
  generatedAt: string;
}

export interface NegotiationOfferApiShape {
  id: string;
  negotiationId: string;
  offeredBy: string;
  offeredByRole: string;
  price: number;
  windows: Record<string, unknown>;
  specialHandling: string[];
  waitingTimeFee: number | undefined;
  additionalServices: string[];
  createdAt: string;
}

export interface NegotiationThreadApiShape {
  id: string;
  negotiationId: string;
  listingId: string;
  shipperId: string;
  transporterId: string;
  status: string;
  expiryTimestamp: string;
  acceptedOfferId: string | undefined;
  createdAt: string;
  offers: NegotiationOfferApiShape[];
}

function mapAmendment(row: Record<string, unknown>): ContractAmendmentApiShape {
  return {
    id: String(row.id),
    amendmentId: String(row.amendment_id),
    contractId: String(row.contract_id),
    proposedBy: String(row.proposed_by),
    changeType: String(row.change_type),
    changePayload: (row.change_payload as Record<string, unknown> | null) ?? {},
    approvalStatus: String(row.approval_status),
    versionLink: row.version_link == null ? undefined : Number(row.version_link),
    reviewedBy: row.reviewed_by ? String(row.reviewed_by) : undefined,
    reviewedAt: row.reviewed_at ? String(row.reviewed_at) : undefined,
    decisionNotes: row.decision_notes ? String(row.decision_notes) : undefined,
    createdAt: String(row.created_at),
  };
}

function mapRecurring(row: Record<string, unknown>): RecurringContractApiShape {
  return {
    id: String(row.id),
    recurringId: String(row.recurring_id),
    parentContractId: String(row.parent_contract_id),
    shipperId: String(row.shipper_id),
    transporterId: String(row.transporter_id),
    frequency: String(row.frequency),
    intervalCount: Number(row.interval_count),
    startAt: String(row.start_at),
    nextGenerationAt: String(row.next_generation_at),
    lastGeneratedAt: row.last_generated_at ? String(row.last_generated_at) : undefined,
    status: String(row.status),
    listingTemplate: (row.listing_template as Record<string, unknown> | null) ?? {},
    trackingObligation: (row.tracking_obligation as Record<string, unknown> | null) ?? {},
  };
}

function mapOffer(row: Record<string, unknown>): NegotiationOfferApiShape {
  return {
    id: String(row.id),
    negotiationId: String(row.negotiation_id),
    offeredBy: String(row.offered_by),
    offeredByRole: String(row.offered_by_role),
    price: Number(row.price),
    windows: (row.windows as Record<string, unknown> | null) ?? {},
    specialHandling: (row.special_handling as string[] | null) ?? [],
    waitingTimeFee: row.waiting_time_fee == null ? undefined : Number(row.waiting_time_fee),
    additionalServices: (row.additional_services as string[] | null) ?? [],
    createdAt: String(row.created_at),
  };
}

export class ShipmentManagementRepository {
  async listAmendments(contractId: string): Promise<ContractAmendmentApiShape[]> {
    const supabase = await createClient();
    const result = await supabase
      .schema('logistics_schema').from('contract_amendments')
      .select('*')
      .eq('contract_id', contractId)
      .order('created_at', { ascending: false });
    if (result.error) throw new Error(`Failed to list amendments: ${result.error.message}`);
    return (result.data ?? []).map((row) => mapAmendment(row as Record<string, unknown>));
  }

  async proposeAmendment(
    contractId: string,
    changeType: string,
    changePayload: Record<string, unknown>,
  ): Promise<Record<string, unknown>> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('propose_contract_amendment', {
      p_contract_id: contractId,
      p_change_type: changeType,
      p_change_payload: changePayload,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }

  async decideAmendment(
    amendmentId: string,
    decision: string,
    notes?: string,
  ): Promise<Record<string, unknown>> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('decide_contract_amendment', {
      p_amendment_id: amendmentId,
      p_decision: decision,
      p_notes: notes ?? null,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }

  async listRecurring(contractId: string): Promise<RecurringContractApiShape[]> {
    const supabase = await createClient();
    const result = await supabase
      .schema('logistics_schema').from('recurring_contracts')
      .select('*')
      .eq('parent_contract_id', contractId)
      .order('created_at', { ascending: false });
    if (result.error) throw new Error(`Failed to list recurring contracts: ${result.error.message}`);
    return (result.data ?? []).map((row) => mapRecurring(row as Record<string, unknown>));
  }

  async listRecurringGenerations(recurringId: string): Promise<RecurringGenerationApiShape[]> {
    const supabase = await createClient();
    const result = await supabase
      .schema('logistics_schema').from('recurring_contract_generations')
      .select('*')
      .eq('recurring_contract_id', recurringId)
      .order('generated_at', { ascending: false });
    if (result.error) throw new Error(`Failed to list recurring generations: ${result.error.message}`);
    return (result.data ?? []).map((row) => ({
      id: String((row as Record<string, unknown>).id),
      recurringContractId: String((row as Record<string, unknown>).recurring_contract_id),
      periodKey: String((row as Record<string, unknown>).period_key),
      childListingId: String((row as Record<string, unknown>).child_listing_id),
      generatedAt: String((row as Record<string, unknown>).generated_at),
    }));
  }

  async createRecurring(input: {
    parentContractId: string;
    frequency: string;
    intervalCount: number;
    startAt: string;
    listingTemplate: Record<string, unknown>;
    trackingObligation?: Record<string, unknown>;
  }): Promise<Record<string, unknown>> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('create_recurring_contract', {
      p_parent_contract_id: input.parentContractId,
      p_frequency: input.frequency,
      p_interval_count: input.intervalCount,
      p_start_at: input.startAt,
      p_listing_template: input.listingTemplate,
      p_tracking_obligation: input.trackingObligation ?? {},
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }

  async generateRecurring(recurringId: string, periodKey?: string): Promise<Record<string, unknown>> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('generate_recurring_listing', {
      p_recurring_id: recurringId,
      p_period_key: periodKey ?? null,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }

  async openNegotiation(
    listingId: string,
    transporterId: string,
    expiryTimestamp?: string,
  ): Promise<Record<string, unknown>> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('open_negotiation', {
      p_listing_id: listingId,
      p_transporter_id: transporterId,
      p_expiry_timestamp: expiryTimestamp ?? null,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }

  async listNegotiations(listingId?: string): Promise<NegotiationThreadApiShape[]> {
    const supabase = await createClient();

    let threadQuery = supabase
      .schema('logistics_schema').from('negotiation_threads')
      .select('*')
      .order('created_at', { ascending: false });
    if (listingId) threadQuery = threadQuery.eq('listing_id', listingId);

    const threadResult = await threadQuery;
    if (threadResult.error) throw new Error(`Failed to list negotiations: ${threadResult.error.message}`);
    const threads = (threadResult.data ?? []) as Record<string, unknown>[];
    if (threads.length === 0) return [];

    const offerResult = await supabase
      .schema('logistics_schema').from('negotiation_offers')
      .select('*')
      .in('negotiation_id', threads.map((thread) => String(thread.id)))
      .order('created_at', { ascending: true });
    if (offerResult.error) throw new Error(`Failed to list negotiation offers: ${offerResult.error.message}`);

    const offersByThread = new Map<string, NegotiationOfferApiShape[]>();
    for (const row of (offerResult.data ?? []) as Record<string, unknown>[]) {
      const offer = mapOffer(row);
      const list = offersByThread.get(offer.negotiationId) ?? [];
      list.push(offer);
      offersByThread.set(offer.negotiationId, list);
    }

    return threads.map((thread) => ({
      id: String(thread.id),
      negotiationId: String(thread.negotiation_id),
      listingId: String(thread.listing_id),
      shipperId: String(thread.shipper_id),
      transporterId: String(thread.transporter_id),
      status: String(thread.status),
      expiryTimestamp: String(thread.expiry_timestamp),
      acceptedOfferId: thread.accepted_offer_id ? String(thread.accepted_offer_id) : undefined,
      createdAt: String(thread.created_at),
      offers: offersByThread.get(String(thread.id)) ?? [],
    }));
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
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('submit_negotiation_offer', {
      p_negotiation_id: input.negotiationId,
      p_price: input.price,
      p_windows: input.windows ?? {},
      p_special_handling: input.specialHandling ?? [],
      p_waiting_time_fee: input.waitingTimeFee ?? null,
      p_additional_services: input.additionalServices ?? [],
      p_expiry_timestamp: input.expiryTimestamp ?? null,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }

  async decideOffer(
    negotiationId: string,
    offerId: string,
    decision: string,
  ): Promise<Record<string, unknown>> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('decide_negotiation_offer', {
      p_negotiation_id: negotiationId,
      p_offer_id: offerId,
      p_decision: decision,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }
}

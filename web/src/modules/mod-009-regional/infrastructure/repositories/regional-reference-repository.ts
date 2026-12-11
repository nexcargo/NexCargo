// NexCargo I-8 Stage E - WP-7 regional / border reference reads.
//
// Reads run under the caller's session. RLS on regions, corridors, border events,
// decisions and compliance checks is the visibility boundary; this repository
// never uses a service-role client. Writes go through the SECURITY DEFINER
// functions created by migration 111 so authorization is decided in the database.

import { createClient } from '@/lib/supabase/server';

export interface RegionApiShape {
  regionId: string;
  name: string;
  countryCode: string;
  activeStatus: boolean;
  defaultLanguage: string;
  supportedLanguages: string[];
  currencyCode: string;
}

export interface CorridorApiShape {
  corridorId: string;
  code: string;
  name: string;
  originRegionId: string;
  destinationRegionId: string;
  intermediateRegionIds: string[];
  permittedTransportModes: string[];
  riskLevel: string;
  activeStatus: boolean;
  averageTransitTimeDays: number;
}

export interface BorderEventApiShape {
  id: string;
  borderEventId: string;
  trackingId: string;
  borderPostId: string | undefined;
  corridorId: string | undefined;
  fromRegionId: string | undefined;
  toRegionId: string | undefined;
  entryTimestamp: string;
  exitTimestamp: string | undefined;
  validationStatus: string;
  clearanceStatus: string;
  eventSource: string;
  delayMinutes: number;
  notes: string | undefined;
  lastRecordedAt: string | undefined;
}

export interface BorderDecisionApiShape {
  id: string;
  borderEventId: string;
  fieldName: string;
  oldValue: string | undefined;
  newValue: string | undefined;
  actorId: string | undefined;
  reason: string | undefined;
  recordedAt: string;
}

export interface ComplianceCheckApiShape {
  id: string;
  complianceCheckId: string;
  shipmentId: string;
  trackingId: string | undefined;
  checkpointType: string;
  status: string;
  requiredDocuments: string[];
  findings: Record<string, unknown>;
  notes: string | undefined;
  checkedAt: string;
}

export class RegionalReferenceRepository {
  async listRegions(): Promise<RegionApiShape[]> {
    const supabase = await createClient();
    const result = await supabase
      .schema('logistics_schema').from('regions')
      .select('*')
      .eq('active_status', true)
      .order('name');

    if (result.error) throw new Error(`Failed to list regions: ${result.error.message}`);
    return (result.data ?? []).map((row: Record<string, unknown>) => ({
      regionId: String(row.region_id),
      name: String(row.name),
      countryCode: String(row.country_code),
      activeStatus: Boolean(row.active_status),
      defaultLanguage: String(row.default_language),
      supportedLanguages: (row.supported_languages as string[] | null) ?? [],
      currencyCode: String(row.currency_code),
    }));
  }

  async listCorridors(): Promise<CorridorApiShape[]> {
    const supabase = await createClient();
    const result = await supabase
      .schema('logistics_schema').from('logistics_corridors')
      .select('*')
      .eq('active_status', true)
      .order('code');

    if (result.error) throw new Error(`Failed to list corridors: ${result.error.message}`);
    return (result.data ?? []).map((row: Record<string, unknown>) => ({
      corridorId: String(row.corridor_id),
      code: String(row.code),
      name: String(row.name),
      originRegionId: String(row.origin_region_id),
      destinationRegionId: String(row.destination_region_id),
      intermediateRegionIds: (row.intermediate_region_ids as string[] | null) ?? [],
      permittedTransportModes: (row.permitted_transport_modes as string[] | null) ?? [],
      riskLevel: String(row.risk_level),
      activeStatus: Boolean(row.active_status),
      averageTransitTimeDays: Number(row.average_transit_time_days),
    }));
  }

  async listBorderEvents(trackingId: string): Promise<BorderEventApiShape[]> {
    const supabase = await createClient();
    const result = await supabase
      .schema('logistics_schema').from('border_crossing_events')
      .select('*')
      .eq('tracking_id', trackingId)
      .order('entry_timestamp', { ascending: false });

    if (result.error) throw new Error(`Failed to list border events: ${result.error.message}`);
    return (result.data ?? []).map((row: Record<string, unknown>) => ({
      id: String(row.id),
      borderEventId: String(row.border_event_id),
      trackingId: String(row.tracking_id),
      borderPostId: row.border_post_id ? String(row.border_post_id) : undefined,
      corridorId: row.corridor_id ? String(row.corridor_id) : undefined,
      fromRegionId: row.from_region_id ? String(row.from_region_id) : undefined,
      toRegionId: row.to_region_id ? String(row.to_region_id) : undefined,
      entryTimestamp: String(row.entry_timestamp),
      exitTimestamp: row.exit_timestamp ? String(row.exit_timestamp) : undefined,
      validationStatus: String(row.validation_status),
      clearanceStatus: String(row.clearance_status),
      eventSource: String(row.event_source),
      delayMinutes: Number(row.delay_minutes ?? 0),
      notes: row.notes ? String(row.notes) : undefined,
      lastRecordedAt: row.last_recorded_at ? String(row.last_recorded_at) : undefined,
    }));
  }

  async listBorderDecisions(borderEventIds: string[]): Promise<BorderDecisionApiShape[]> {
    if (borderEventIds.length === 0) return [];
    const supabase = await createClient();
    const result = await supabase
      .schema('logistics_schema').from('border_transition_decisions')
      .select('*')
      .in('border_event_id', borderEventIds)
      .order('recorded_at', { ascending: true });

    if (result.error) throw new Error(`Failed to list border decisions: ${result.error.message}`);
    return (result.data ?? []).map((row: Record<string, unknown>) => ({
      id: String(row.id),
      borderEventId: String(row.border_event_id),
      fieldName: String(row.field_name),
      oldValue: row.old_value == null ? undefined : String(row.old_value),
      newValue: row.new_value == null ? undefined : String(row.new_value),
      actorId: row.actor_id ? String(row.actor_id) : undefined,
      reason: row.reason ? String(row.reason) : undefined,
      recordedAt: String(row.recorded_at),
    }));
  }

  async listComplianceChecks(shipmentId: string): Promise<ComplianceCheckApiShape[]> {
    const supabase = await createClient();
    const result = await supabase
      .schema('logistics_schema').from('shipment_compliance_checks')
      .select('*')
      .eq('shipment_id', shipmentId)
      .order('checked_at', { ascending: false });

    if (result.error) throw new Error(`Failed to list compliance checks: ${result.error.message}`);
    return (result.data ?? []).map((row: Record<string, unknown>) => ({
      id: String(row.id),
      complianceCheckId: String(row.compliance_check_id),
      shipmentId: String(row.shipment_id),
      trackingId: row.tracking_id ? String(row.tracking_id) : undefined,
      checkpointType: String(row.checkpoint_type),
      status: String(row.status),
      requiredDocuments: (row.required_documents as string[] | null) ?? [],
      findings: (row.findings as Record<string, unknown> | null) ?? {},
      notes: row.notes ? String(row.notes) : undefined,
      checkedAt: String(row.checked_at),
    }));
  }

  async assignCorridor(shipmentId: string, corridorId: string, method: string): Promise<Record<string, unknown>> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('assign_shipment_corridor', {
      p_shipment_id: shipmentId,
      p_corridor_id: corridorId,
      p_method: method,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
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
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('record_border_transition_status', {
      p_border_event_id: input.borderEventId,
      p_validation_status: input.validationStatus ?? null,
      p_clearance_status: input.clearanceStatus ?? null,
      p_delay_minutes: input.delayMinutes ?? null,
      p_from_region_id: input.fromRegionId ?? null,
      p_to_region_id: input.toRegionId ?? null,
      p_notes: input.notes ?? null,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }

  async recordComplianceCheck(input: {
    shipmentId: string;
    checkpointType: string;
    status: string;
    requiredDocuments?: string[];
    findings?: Record<string, unknown>;
    notes?: string;
  }): Promise<Record<string, unknown>> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('record_shipment_compliance_check', {
      p_shipment_id: input.shipmentId,
      p_checkpoint_type: input.checkpointType,
      p_status: input.status,
      p_required_documents: input.requiredDocuments ?? [],
      p_findings: input.findings ?? {},
      p_notes: input.notes ?? null,
    });
    if (error) throw new Error(error.message);
    return data as Record<string, unknown>;
  }
}

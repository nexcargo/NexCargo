// NexCargo MOD-001 — Integration Wiring Utilities
// Authorized by HAO-WAVE1-004 — Wave 1 Increment 4: API Endpoints & Integration Wiring
// Provides modular integration adapters for Wave 1 API endpoints.
// All integrations are advisory-only; no autonomous action or execution.

import type { AuditEvent } from '@/shared/standards/audit-event-format';
import type { CorrelationContext } from '@/shared/types/core';
import type { ShipmentListing } from '@/modules/mod-001-marketplace/domain/types/listings';
import type { TransportOffer } from '@/modules/mod-001-marketplace/domain/types/offers';
import type { MatchProposal } from '@/modules/mod-001-marketplace/domain/types/matches';
import type { AdvisoryQuote } from '@/modules/mod-001-marketplace/domain/types/quotes';

// ============================================================
// MOD-011 Contract Framework Integration
// ============================================================

/**
 * Wraps a marketplace response in the MOD-011 contract framework structure.
 * Per MOD-011 §4.1 (Integration Contract Object) + §4.6 (API Version Record).
 * 
 * This is a structural wrapper — it does NOT execute external API calls.
 * Actual external exposure is handled by MOD-011 infrastructure layer.
 */
export interface MarketplaceContractResponse<T> {
  /** Contract metadata per S-03 */
  contract: {
    version: string;
    status: 'ACTIVE' | 'DEPRECATED' | 'TESTING' | 'SUNSET';
    ownerModule: 'MOD-001';
  };
  /** API response payload */
  data: T;
  /** Request correlation ID for traceability */
  correlationId: string;
}

/**
 * Creates a contract-wrapped response for marketplace API operations.
 * @param data - Response payload
 * @param correlationId - Request correlation ID
 * @returns Contract-wrapped response object
 */
export function wrapInContractFramework<T>(data: T, correlationId: string): MarketplaceContractResponse<T> {
  return {
    contract: {
      version: '1.0.0',
      status: 'ACTIVE',
      ownerModule: 'MOD-001',
    },
    data,
    correlationId,
  };
}

// ============================================================
// MOD-017 Observability Integration
// ============================================================

/**
 * Structured log entry conforming to MOD-017 §4.1 logging format.
 * Per Wave 0 shared standard S-01 audit event alignment.
 */
export interface MarketplaceLogEntry {
  level: 'INFO' | 'WARNING' | 'ERROR' | 'CRITICAL';
  message: string;
  moduleId: 'MOD-001';
  correlationId: string;
  timestamp: string;
  operation: string; // e.g., 'listingCreated', 'matchGenerated'
  metadata?: Record<string, unknown>;
}

/**
 * Creates a structured log entry for marketplace operations.
 * Per MOD-017 §4.1 structured logging requirement.
 * 
 * Note: This creates the log entry object only. Actual emission
 * is handled by the application layer's logging infrastructure.
 * 
 * @param params - Log entry parameters
 * @returns Structured log entry object
 */
export function createMarketplaceLogEntry(params: Partial<MarketplaceLogEntry>): MarketplaceLogEntry {
  return {
    level: 'INFO',
    moduleId: 'MOD-001',
    timestamp: new Date().toISOString(),
    ...params,
  } as MarketplaceLogEntry;
}

/**
 * Records a metric for marketplace operations.
 * Per MOD-017 §4.2 metrics collection framework.
 * 
 * Note: This records the metric object only. Actual metric emission
 * is handled by the application layer's metrics infrastructure.
 * 
 * @param metricName - Name of the metric
 * @param value - Metric value
 * @param unit - Metric unit
 * @param tags - Additional tags
 */
export function recordMarketplaceMetric(
  metricName: string,
  value: number,
  unit: string = 'count',
  tags?: Record<string, string>,
): void {
  // Stub: In production, this would emit to MOD-017 metrics infrastructure.
  // For development, we log the metric creation for observability.
  const logEntry = createMarketplaceLogEntry({
    level: 'INFO',
    message: `Marketplace metric recorded: ${metricName}=${value}${unit}`,
    operation: 'metricRecording',
    metadata: { metricName, value, unit, tags },
  });
  // In production: emit to metrics infrastructure
  // For now, the log entry serves as an observable artifact
  void logEntry;
}

// ============================================================
// MOD-010 RBAC Integration
// ============================================================

/**
 * RBAC permission evaluation result.
 * Per MOD-010 §4.1–§4.2 RBAC model.
 */
export interface RBACEvaluationResult {
  /** Whether the action is permitted */
  permitted: boolean;
  /** Role that was evaluated */
  role: string;
  /** Resource being accessed */
  resource: string;
  /** Action being performed */
  action: string;
  /** Reason if denied */
  reason?: string;
}

/**
 * Evaluates RBAC permissions for marketplace operations.
 * Per MOD-010 §4.1 (RoleDefinition) + §4.2 (PermissionBoundary).
 * 
 * This is an advisory evaluation — it returns the result but does NOT
 * enforce access control at the request level. Enforcement happens via
 * middleware configured in other modules.
 * 
 * @param role - User role per approved taxonomy: SHIPPER/TRANSPORTER/DRIVER/DISPATCHER/MODERATOR/ADMIN/SUPER_ADMIN
 * @param resource - Resource being accessed (e.g., 'listings', 'offers')
 * @param action - Action being performed (e.g., 'create', 'read', 'update', 'delete')
 * @returns RBAC evaluation result
 */
export function evaluateRBAC(role: string, resource: string, action: string): RBACEvaluationResult {
  // Simplified RBAC rules for Wave 1
  // Full implementation uses MOD-010 RoleDefinition/PermissionBoundary
  //
  // SUPER ADMIN PRIVILEGE HIERARCHY (HAO-R-003 RESOLVED):
  // - SUPER_ADMIN has full MODERATOR capability + full ADMIN capability + SUPER_ADMIN-only capability
  // - Effective permission set = moderator roles ∪ admin roles ∪ super_admin roles
  // - Regular roles (Shipper, Transporter, Driver, Dispatcher) operate below Admin/Moderator tier
  //
  // PER-HIERARCHY RESOURCE ASSIGNMENTS:
  // - listings: read=SHIPPER(own)+TRANSPORTER(published)+ADMIN+MODERATOR(governance)+SUPER_ADMIN; create=SHIPPER+ADMIN+SUPER_ADMIN
  // - offers: read=TRANSPORTER(own)+SHIPPER(listing-owner)+ADMIN+MODERATOR(governance)+SUPER_ADMIN; create=TRANSPORTER+ADMIN+SUPER_ADMIN
  // - matching: execute=SHIPPER+ADMIN+MODERATOR(governance)+SUPER_ADMIN, read+execute=DISPATCHER(operational)
  // - quotes: read=SHIPPER(listing-owner)+ADMIN+MODERATOR(governance)+SUPER_ADMIN
  //
  // A resource absent from this table denies EVERY role, because the lookup below falls back to an empty
  // list. That fail-closed default is safe but silent, so a resource is listed here when a route calls the
  // guard for it — see the I-2 ITEM 6 citations beside each new entry.

  const allowedRoles: Record<string, string[]> = {
    bookings: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    booking_read: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    booking_create: ['SHIPPER'],
    booking_update: ['SHIPPER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    booking_confirm: ['SHIPPER'],
    listings: ['SHIPPER', 'ADMIN', 'SUPER_ADMIN', 'MODERATOR'],
    offers: ['TRANSPORTER', 'SHIPPER', 'ADMIN', 'SUPER_ADMIN', 'MODERATOR'],
    matching: ['SHIPPER', 'ADMIN', 'SUPER_ADMIN', 'MODERATOR', 'DISPATCHER'],
    quotes: ['SHIPPER', 'ADMIN', 'SUPER_ADMIN', 'MODERATOR'],
    tracking: ['ADMIN', 'SUPER_ADMIN'],
    // MOD-003 §7.3:995 "Visibility MUST be role-dependent (shipper, transporter, driver, admin)" and §4.4:411.
    // Dispatcher is absent: their read comes from an explicit delegation, which assertApiAuthorization checks
    // before this table. Driver is absent because a Driver account resolves to no marketplace role at all
    // (I-2 Part A; Driver provisioning is outside I-2), so there is nothing to authorize against yet.
    tracking_read: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    tracking_status: ['TRANSPORTER', 'DISPATCHER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    // I-8 Stage E WP-7: MOD-009 regional reference and border operations. Reads are
    // party/governance; corridor assignment is a shipment-party action (the database
    // function re-checks shipment ownership). Border transition observations are made
    // by the Transporter or governance; a Driver reaches the database function
    // directly and never resolves to a marketplace role, so is absent here. Compliance
    // evidence is advisory and governance-recorded.
    regional_read: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    regional_assign: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    border_record: ['TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    compliance_record: ['MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    // I-8 Stage E WP-8: MOD-002 amendment, recurring contract and pre-booking
    // negotiation. Ownership, counterparty consent and lifecycle are enforced by the
    // SECURITY DEFINER functions; these keys only bound the account classes that may
    // attempt the operation. Recurring schedule creation is a Shipper authority.
    contract_amend: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    contract_recurring: ['SHIPPER', 'ADMIN', 'SUPER_ADMIN'],
    negotiation: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    pod: ['ADMIN', 'SUPER_ADMIN', 'MODERATOR'],
    // F-I5-02: POD submission is a Transporter operational act, distinct from platform-only POD
    // verification (pod + update above). Migration 063's INSERT policy admits exactly the effective
    // TRANSPORTER that owns the booking, so submission needs its own fine-grained key
    // (booking_create precedent): adding TRANSPORTER to `pod` would also grant pod + update, i.e.
    // self-verification, which MOD-003 §4.6 and the unchanged UPDATE policy forbid. No delegation
    // scope maps to pod_create, so a Dispatcher cannot reach it. DRIVER is not an account class.
    pod_create: ['TRANSPORTER'],
    documents: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    // MOD-014 fleet registry. PROMPT 0 v1.3:935 makes a Transporter the actor "that manages its transport
    // operations, fleet, Drivers, and delegated operational personnel", and :959 keeps FLEET_OWNER as a
    // Transporter-domain capability rather than a role. Governance read is MOD-010 §4.1 moduleAccessList
    // oversight, matching how bookings/listings/quotes already treat MODERATOR. Dispatcher access is
    // delegation-only (role-authority), never a row-wide grant, so DISPATCHER is deliberately absent.
    fleet: ['TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    fleet_vehicles: ['TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    fleet_assignments: ['TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    // MOD-015 §4.1:291 "Support must be role-aware (shipper, transporter, driver)": a participant files for
    // themselves; §6.x escalation is exercised by users holding canonical governance roles (MOD-015:143,521).
    support_tickets: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    // MOD-015 §5.2 / §7.3 + PROMPT 0 v1.3 §PERMISSION RULES: participants bring their own
    // disputes; MODERATOR investigates, recommends and handles non-financial case work;
    // only ADMIN/SUPER_ADMIN decide a financial outcome. Actions are split below so a single
    // `update` grant cannot admit MODERATOR to the financial resolution path:
    //   read    - participant (RLS-scoped) or governance oversight.
    //   create  - dispute participation (global create excludes MODERATOR/DISPATCHER).
    //   update  - operational handling (review, escalation, non-financial transitions).
    //   resolve - financial outcome; reserved to ADMIN/SUPER_ADMIN by the `resolve` action.
    disputes: ['SHIPPER', 'TRANSPORTER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    payment_initiate: ['SHIPPER', 'ADMIN', 'SUPER_ADMIN'],
    payment_read: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    reconciliation_read: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    // R-1 / D-I6-02: financial settlement authority, deliberately split per operation instead of a single
    // `financial` resource. That coarser key was absent, so every settlement call failed closed with no role
    // able to reach the handler. One shared key would also be unsafe: the global `execute` action admits
    // MODERATOR and DISPATCHER, which financial policy forbids.
    //   create  — the paying party records a settlement intent (MOD-013 §4.3 / route contract "SHIPPER or ADMIN").
    //   approve — reserved to SUPER_ADMIN; approve_settlement() raises ACCESS_DENIED_APPROVAL otherwise.
    //   execute — mirrors 078 execute_settlement(): booking shipper, ADMIN or SUPER_ADMIN. MODERATOR and
    //             TRANSPORTER are absent at the resource level, so they stay excluded regardless of action.
    settlement_create: ['SHIPPER', 'ADMIN', 'SUPER_ADMIN'],
    settlement_approve: ['SUPER_ADMIN'],
    settlement_execute: ['SHIPPER', 'ADMIN', 'SUPER_ADMIN'],
    // I-7.4.1: refunds have their own authority surface. Requesting is a participant action
    // (or governance); authorizing and rejecting are financial decisions reserved to
    // ADMIN/SUPER_ADMIN. MODERATOR is absent from every refund resource, so a moderation
    // grant can never be widened into a refund write even if the route layer were bypassed.
    refund_request: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    refund_read: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    refund_authorize: ['ADMIN', 'SUPER_ADMIN'],
    refund_reject: ['ADMIN', 'SUPER_ADMIN'],
    // I-7.4.2: preparation and submission are financial acts reserved to
    // ADMIN/SUPER_ADMIN. MODERATOR is absent from every refund action.
    // NOTE: refund_submit is intentionally not wired to any authenticated client
    // route. Actual provider submission runs through the service-role execution
    // service (submit_refund_execution is service_role-only), so this RBAC entry
    // documents the governance-tier boundary and cannot authorize a direct call.
    refund_prepare: ['ADMIN', 'SUPER_ADMIN'],
    refund_submit: ['ADMIN', 'SUPER_ADMIN'],
    // I-7 WS3: operational surfaces are governance-only. MODERATOR remains absent
    // from every financial execution or adjudication path.
    provider_readiness: ['ADMIN', 'SUPER_ADMIN'],
    chargebacks: ['ADMIN', 'SUPER_ADMIN'],
    recovery: ['ADMIN', 'SUPER_ADMIN'],
    reconciliation_exceptions: ['ADMIN', 'SUPER_ADMIN'],
    financial_operations: ['ADMIN', 'SUPER_ADMIN'],
  };

  const allowedActions: Record<string, string[]> = {
    create: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    read: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN', 'MODERATOR', 'DISPATCHER'],
    update: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN', 'MODERATOR'],
    delete: ['ADMIN', 'SUPER_ADMIN'],
    execute: ['SHIPPER', 'ADMIN', 'SUPER_ADMIN', 'MODERATOR', 'DISPATCHER'],
    status_update: ['TRANSPORTER', 'DISPATCHER', 'MODERATOR', 'ADMIN', 'SUPER_ADMIN'],
    payment_read: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    reconciliation_read: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    // R-1: settlement approval is its own action so it cannot inherit the broader `update` role set.
    approve: ['SUPER_ADMIN'],
    // I-7.3.1: a dispute resolved to a financial outcome (release/refund/split) is a financial
    // decision, never a moderation action. MODERATOR is deliberately absent here even though it
    // holds `disputes` + `update`; MOD-005 §4.4 and PROMPT 0 v1.3 permit only ADMIN/SUPER_ADMIN.
    resolve: ['ADMIN', 'SUPER_ADMIN'],
    // I-7.4.1: refund authority. Requesting is participant-scoped in the RPC; authorization and
    // rejection are the financial acts and are governance-only. MODERATOR never appears here.
    refund_request: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    refund_read: ['SHIPPER', 'TRANSPORTER', 'ADMIN', 'SUPER_ADMIN'],
    refund_authorize: ['ADMIN', 'SUPER_ADMIN'],
    refund_reject: ['ADMIN', 'SUPER_ADMIN'],
    // I-7.4.2: preparation and submission are financial acts reserved to
    // ADMIN/SUPER_ADMIN. MODERATOR is absent from every refund action.
    refund_prepare: ['ADMIN', 'SUPER_ADMIN'],
    refund_submit: ['ADMIN', 'SUPER_ADMIN'],
    // I-7 WS3 operational actions. None is available to MODERATOR.
    provider_readiness_read: ['ADMIN', 'SUPER_ADMIN'],
    chargeback_ingest: ['ADMIN', 'SUPER_ADMIN'],
    chargeback_decide: ['ADMIN', 'SUPER_ADMIN'],
    recovery_record: ['ADMIN', 'SUPER_ADMIN'],
    reconciliation_resolve: ['ADMIN', 'SUPER_ADMIN'],
    financial_process: ['ADMIN', 'SUPER_ADMIN'],
  };
  
  const resourceRoles = allowedRoles[resource] || [];
  const actionRoles = allowedActions[action] || [];
  
  // Role must be in both lists for the resource and action
  const hasResourceAccess = resourceRoles.includes(role);
  const hasActionAccess = actionRoles.includes(role);
  
  if (!hasResourceAccess) {
    return {
      permitted: false,
      role,
      resource,
      action,
      reason: `Role '${role}' is not authorized to access resource '${resource}'`,
    };
  }
  
  if (!hasActionAccess) {
    return {
      permitted: false,
      role,
      resource,
      action,
      reason: `Role '${role}' does not have '${action}' permission on '${resource}'`,
    };
  }
  
  return {
    permitted: true,
    role,
    resource,
    action,
  };
}

// ============================================================
// MOD-002 Handoff Integration (Stub-Compatible Boundary)
// ============================================================

/**
 * Handoff payload for accepted match → MOD-002 Booking & Contract Management.
 * Per MOD-001 §4.3 handoff boundary: "transfers the selected match for contract formation."
 * 
 * This is a stub-compatible boundary — it returns structured data that
 * WILL BE wired to MOD-002 when that module is implemented in Wave 2.
 * For Wave 1, it provides the data structure without executing the handoff.
 */
export interface MOD002HandoffPayload {
  /** The accepted match proposal data */
  matchProposal: Omit<MatchProposal, 'id' | 'created_at' | 'updated_at' | 'version' | 'bumpVersion' | 'toJSON'>;
  /** The associated listing */
  listing: Omit<ShipmentListing, 'id' | 'created_at' | 'updated_at' | 'version' | 'bumpVersion' | 'toJSON'>;
  /** The associated offer */
  offer: Omit<TransportOffer, 'id' | 'created_at' | 'updated_at' | 'version' | 'bumpVersion' | 'toJSON'>;
  /** Correlation ID for traceability */
  correlationId: string;
  /** Handoff timestamp */
  handoffTimestamp: string;
}

/**
 * Prepares accepted-match handoff data for MOD-002.
 * Per MOD-001 §5.3 acceptance rule: "triggers handoff to MOD-002 (Booking & Contract Management)."
 * 
 * WARNING: This does NOT execute the handoff. It only prepares the data structure.
 * Actual handoff execution requires MOD-002 implementation (Wave 2).
 * 
 * @param matchProposal - The accepted match proposal
 * @param listing - The associated listing
 * @param offer - The associated offer
 * @param correlationId - Request correlation ID
 * @returns Prepared handoff payload (NOT executed)
 */
export function prepareMOD002Handoff(
  matchProposal: MatchProposal,
  listing: ShipmentListing,
  offer: TransportOffer,
  correlationId: string,
): MOD002HandoffPayload {
  return {
    matchProposal: {
      matchId: matchProposal.matchId,
      listingId: matchProposal.listingId,
      offerId: matchProposal.offerId,
      matchScore: matchProposal.matchScore,
      rankingPosition: matchProposal.rankingPosition,
      status: matchProposal.status,
      reasoningTrace: matchProposal.reasoningTrace ?? undefined,
    },
    listing: {
      listingId: listing.listingId,
      shipperId: listing.shipperId,
      origin: listing.origin,
      destination: listing.destination,
      cargoType: listing.cargoType,
      weightKg: listing.weightKg,
      volumeM3: listing.volumeM3,
      timeWindow: listing.timeWindow,
      pricingModel: listing.pricingModel,
      status: listing.status,
      publishedAt: listing.publishedAt,
      title: listing.title,
      description: listing.description,
      acceptedVehicleTypes: listing.acceptedVehicleTypes,
    },
    offer: {
      offerId: offer.offerId,
      transporterId: offer.transporterId,
      listingId: offer.listingId,
      priceProposal: offer.priceProposal,
      availabilityWindow: offer.availabilityWindow,
      vehicleType: offer.vehicleType,
      declaredCapacity: offer.declaredCapacity,
      status: offer.status,
      notes: offer.notes,
    },
    correlationId,
    handoffTimestamp: new Date().toISOString(),
  };
}

// ============================================================
// MOD-016 Notification Integration (Stub-Compatible Boundary)
// ============================================================

/**
 * Notification payload for marketplace events.
 * Per MOD-016 notification channel types.
 * 
 * This is a stub-compatible boundary — it structures notification
 * data that WILL BE emitted to MOD-016 when that module is implemented.
 * For Wave 1, it provides the data structure without emitting notifications.
 */
export interface MarketplacenotificationPayload {
  recipientId: string;
  channel: 'IN_APP' | 'EMAIL' | 'SMS' | 'PUSH' | 'WHATSAPP';
  subject: string;
  body: string;
  eventType: string; // e.g., 'listingPublished', 'offerAccepted'
  correlationId: string;
}

/**
 * Prepares notification payload for marketplace events.
 * Per MOD-001 §8 event consumption by MOD-016.
 * 
 * WARNING: This does NOT emit notifications. It only prepares the payload.
 * Actual notification emission requires MOD-016 implementation (Wave 2).
 * 
 * @param params - Notification parameters
 * @returns Prepared notification payload (NOT emitted)
 */
export function prepareMarketplacenotification(params: {
  recipientId: string;
  channel: 'IN_APP' | 'EMAIL' | 'SMS' | 'PUSH' | 'WHATSAPP';
  subject: string;
  body: string;
  eventType: string;
  correlationId: string;
}): MarketplacenotificationPayload {
  return {
    recipientId: params.recipientId,
    channel: params.channel,
    subject: params.subject,
    body: params.body,
    eventType: params.eventType,
    correlationId: params.correlationId,
  };
}

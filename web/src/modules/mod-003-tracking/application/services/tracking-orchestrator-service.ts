// NexCargo MOD-003 — Tracking Orchestrator Service (C7-001 Phase 1)
// Owner: MOD-003 Tracking & Visibility Module
// Wires state machine validation + repository persistence for tracking initialization
// C7-002: Atomic status updates via public.atomic_tracking_status_update() RPC

import { TrackingRecordRepository } from '../../infrastructure/repositories/tracking-record-repository';
import { TrackingEventRepository } from '../../infrastructure/repositories/tracking-event-repository';
import { PodRepository } from '../../infrastructure/repositories/pod-repository';
import type { CreateTrackingRecordParams, TrackingRecordApiShape } from '../../infrastructure/repositories/tracking-record-repository';
import type { CreateTrackingEventParams } from '../../infrastructure/repositories/tracking-event-repository';
import { applyTrackingTransition, isTrackingTerminal } from '@/modules/mod-003-tracking/domain/services/tracking-state-machine';
import { ValidationError } from '@/shared/errors/app-errors';
import { ShipmentStatus, EventClassification, EventCriticality } from '@/shared/types/enums';
import { createClient } from '@/lib/supabase/server';
import { InMemoryEventEmitter } from '@/shared/events/emitter';

/**
 * Service that orchestrates tracking record initialization from a confirmed booking.
 */
export class TrackingOrchestratorService {
  private readonly trackingRecordRepo = new TrackingRecordRepository();
  private readonly trackingEventRepo = new TrackingEventRepository();
  private readonly podRepo = new PodRepository();

  /**
   * Initialize tracking record when a booking reaches CONFIRMED status.
   * This is the operational trigger for C7-001.
   * When contract pipeline becomes operational, this will receive an optional contractId parameter.
   * 
   * @param bookingId - The confirmed booking ID
   * @param transportContractId - Optional contract reference (nullable until contract pipeline operational)
   */
  async initializeTracking(bookingId: string, transportContractId?: string | null): Promise<TrackingRecordApiShape> {
    // Validate booking exists first
    const existingRecord = await this.trackingRecordRepo.getByBookingId(bookingId);
    if (existingRecord) {
      throw new ValidationError(`Tracking record already exists for booking ${bookingId}`);
    }

    // Generate tracking reference
    const trackingRef = `TRK-${new Date().toISOString().slice(0, 10).replace(/-/g, '')}-${Math.random().toString(36).substring(2, 8).toUpperCase()}`;

    // Create tracking record with CREATED status
    const params: CreateTrackingRecordParams = {
      trackingRef,
      bookingId,
      contractId: transportContractId ?? null,
    };

    const record = await this.trackingRecordRepo.create(params);

    // Create first event: TrackingInitialized
    await this.createInternalEvent({
      trackingId: record.id,
      eventType: 'TRACKING_INITIALISED',
      source: 'SYSTEM',
      stateFrom: undefined,
      stateTo: ShipmentStatus.CREATED,
      metadata: { bookingId },
    });

    return record;
  }

  /**
   * Update tracking status after validating transition against state machine.
   * Uses atomic_tracking_status_update() RPC for transaction integrity:
   * both status UPDATE and event INSERT execute as one DB unit of work.
   */
  async updateTrackingStatus(trackingId: string, targetStatus: string, sourceModule: string): Promise<void> {
    // Get current state
    const record = await this.trackingRecordRepo.getById(trackingId);
    if (!record) {
      throw new ValidationError(`Tracking record ${trackingId} not found`);
    }

    const currentState = record.status as `${ShipmentStatus}`;

    // Validate transition against state machine
    try {
      applyTrackingTransition(currentState, targetStatus as `${ShipmentStatus}`);
    } catch (error) {
      if (error instanceof ValidationError) {
        throw error;
      }
      throw new ValidationError(`Invalid state transition: ${currentState} → ${targetStatus}`);
    }

    // F-I5-02 / MOD-003 §5 + §7.5: Completed requires a submitted AND verified POD.
    // Submission alone (PENDING) or a REJECTED POD does not authorize completion.
    let contractHandledTracking = false;
    if (targetStatus === ShipmentStatus.COMPLETED) {
      const pods = await this.podRepo.getByTrackingId(trackingId);
      if (!pods.some(pod => pod.verificationStatus === 'VERIFIED')) {
        throw new ValidationError(
          `Shipment completion requires a verified POD (MOD-003 §7.5); tracking ${trackingId} has none`,
          { trackingId, podCount: pods.length },
        );
      }

      // F-04/F-05 + lifecycle atomicity: complete the contract AND advance this
      // tracking record DELIVERED -> COMPLETED in one database transaction. The
      // previous two-call ordering could commit contract completion and then fail
      // the tracking mutation. complete_contract_with_tracking() rolls both back
      // on any failure, and replays idempotently.
      contractHandledTracking = await this.completeContractForTracking(record);
    }

    // A legacy/booking-only shipment has no contract: tracking completion still
    // goes through the established atomic tracking RPC below.
    if (contractHandledTracking) return;

    // Execute atomic status + event persistence via Supabase client
    const supabase = await createClient();
    
    const { error } = await supabase.rpc('atomic_tracking_status_update', {
      p_tracking_id: trackingId,
      p_target_status: targetStatus,
      p_source_module: sourceModule || 'MOD-003',
    });

    if (error) {
      throw new Error(`Failed to update tracking status: ${error.message}`);
    }

    // If completing, mark record as completed at timestamp (separate RPC)
    const isTerminal = targetStatus === 'COMPLETED' || targetStatus === 'CANCELLED';
    if (isTerminal && targetStatus === 'COMPLETED') {
      await this.trackingRecordRepo.markCompleted(trackingId);
    }
  }

  /**
   * Complete the contract associated with a tracking record and, in the same
   * database transaction, advance the tracking record DELIVERED -> COMPLETED
   * (I-6.1 D-I6-01 + lifecycle atomicity).
   *
   * public.complete_contract_with_tracking() is the authoritative gate and the
   * transaction boundary: it re-validates the caller's relationship to the
   * contract/booking, both persisted party acceptances, the exact tracking
   * record, and a single VERIFIED POD, then mutates both rows. Any failure rolls
   * both back. This method resolves the contract and propagates failures.
   *
   * @returns true when the database handled the tracking mutation (so the caller
   *          must not issue a second tracking-status write); false for legacy
   *          booking-only shipments that have no contract.
   */
  private async completeContractForTracking(record: TrackingRecordApiShape): Promise<boolean> {
    const supabase = await createClient();

    let contractId = record.contractId ?? null;

    if (!contractId) {
      const { data, error } = await supabase
        .schema('logistics_schema')
        .from('contracts')
        .select('id, acceptance_status')
        .eq('booking_id', record.bookingId)
        .eq('is_deleted', false)
        .maybeSingle();

      if (error) {
        throw new Error(`Failed to resolve contract for booking ${record.bookingId}: ${error.message}`);
      }

      if (!data) {
        // Legacy/booking-only shipments have no contract to complete. Settlement
        // for such shipments is still blocked at the authoritative boundary
        // because escrow records require a COMPLETED contract (D-I6-02).
        return false;
      }

      // An already-COMPLETED contract is not an error: the atomic function
      // replays idempotently and can still repair a tracking record left
      // DELIVERED by the former two-call ordering.
      if (data.acceptance_status !== 'ACTIVE' && data.acceptance_status !== 'COMPLETED') {
        throw new ValidationError(
          `Contract ${data.id} is ${data.acceptance_status}; only ACTIVE contracts may complete with delivery`,
          { contractId: data.id, acceptanceStatus: data.acceptance_status },
        );
      }

      contractId = data.id;
    }

    const { data, error } = await supabase.rpc('complete_contract_with_tracking', {
      p_contract_id: contractId,
      p_correlation_id: null,
    });

    if (error) {
      throw new Error(`Contract completion failed for ${contractId}: ${error.message}`);
    }

    const result = (data ?? {}) as Record<string, unknown>;
    if (result.success !== true) {
      throw new Error(
        `Contract completion was not confirmed for ${contractId}: ${String(result.message ?? 'unknown result')}`,
      );
    }

    // F-06: emit the canonical MOD-002 owned contractCompleted event. Emission is
    // non-blocking (it must not roll back an already-committed completion).
    // R-2: migration 079 persists this event inside the completion transaction and returns
    // its deterministic event_id. Publishing that exact id makes the EventBus dispatch the
    // already-persisted event instead of appending a duplicate, and an idempotent replay
    // ("contract_already_completed") re-dispatches it — recovering a completion whose original
    // publish was lost to a crash between commit and dispatch.
    const persistedEventId = typeof result.event_id === 'string' ? result.event_id : undefined;
    const shouldEmit =
      result.action === 'contract_completed'
      || (result.action === 'contract_already_completed' && persistedEventId !== undefined);

    if (shouldEmit) {
      try {
        const { getEventBus } = await import('@/shared/events/handler-registry');
        const emitter = InMemoryEventEmitter.createEvent({
          eventType: 'contractCompleted',
          sourceModule: 'MOD-002',
          aggregateId: String(contractId),
          aggregateType: 'Contract',
          eventId: persistedEventId,
          payload: {
            contract_id: String(contractId),
            booking_id: record.bookingId,
            tracking_id: result.tracking_id ?? record.id,
            pod_id: result.pod_id ?? null,
            completed_at: result.completed_at ?? null,
            completed_by: result.updated_by ?? null,
          },
          classification: EventClassification.BUSINESS,
          criticality: EventCriticality.CRITICAL,
          correlationId: typeof result.correlation_id === 'string' ? result.correlation_id : undefined,
        });
        await getEventBus().publish(emitter);
      } catch (emissionErr: unknown) {
        const message = emissionErr instanceof Error ? emissionErr.message : String(emissionErr);
        console.error('[TrackingOrchestrator] contractCompleted emission failed (non-blocking):', message);
      }
    }

    return true;
  }

  /**
   * Internal method to create a tracking event without external API call overhead.
   */
  private async createInternalEvent(params: Omit<CreateTrackingEventParams, 'source'> & { source?: string }): Promise<void> {
    await this.trackingEventRepo.create({
      ...params,
      source: params.source || 'SYSTEM',
    });
  }
}

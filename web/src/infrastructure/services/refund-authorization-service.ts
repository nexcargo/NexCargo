// NexCargo I-7.4.1 — Refund Authorization Service
// Authoritative: MOD-005 §4.4, MOD-013 §4.6, PROMPT 0 v1.3 §PERMISSION RULES.
//
// This service only records authority. It never calls a payment provider, never moves
// ledger funds, never advances escrow state, and never marks a refund externally confirmed.
// External submission/confirmation belongs to I-7.4.2.
//
// Every write goes through a SECURITY DEFINER RPC that re-checks the caller's database role,
// so the route-layer RBAC is defence in depth rather than the sole control.

import { createClient } from '@/lib/supabase/server';

export interface RefundRequestParams {
  escrowId: string;
  paymentIntentId: string;
  refundType: string;
  amount: number;
  recipientId: string;
  idempotencyKey: string;
  disputeId?: string | null;
  correlationId?: string;
}

export interface RefundOperationResult {
  success: boolean;
  action: string;
  refundId?: string;
  refundReference?: string;
  status?: string;
  amount?: number;
  currency?: string;
  authorizedBy?: string;
  rejectedBy?: string;
  remainingRefundableBefore?: number;
  remainingRefundableAfter?: number;
  fundsMoved: false;
  externalExecution?: string;
  message: string;
}

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Fields a client may never supply: these are authority or external-execution facts. */
export const FORBIDDEN_CLIENT_REFUND_FIELDS = [
  'status',
  'authorizedBy',
  'authorized_by',
  'authorizedAt',
  'authorized_at',
  'rejectedBy',
  'rejected_by',
  'rejectedAt',
  'rejected_at',
  'rejectionReason',
  'rejection_reason',
  'externalExecutionReference',
  'external_execution_reference',
  'externalConfirmationStatus',
  'external_confirmation_status',
  'confirmedAt',
  'confirmed_at',
  'createdBy',
  'created_by',
  'currency',
] as const;

function stringValue(value: unknown): string | undefined {
  return typeof value === 'string' ? value : undefined;
}

function numberValue(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isFinite(value) ? value : undefined;
}

export class RefundAuthorizationService {
  /** Record a refund request (REQUESTED). Never authorizes or executes. */
  async createRequest(params: RefundRequestParams): Promise<RefundOperationResult> {
    if (!UUID_PATTERN.test(params.escrowId) || !UUID_PATTERN.test(params.paymentIntentId)) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'escrowId and paymentIntentId must be valid UUIDs',
      };
    }
    if (!UUID_PATTERN.test(params.recipientId)) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'recipientId must be a valid UUID',
      };
    }
    if (params.disputeId && !UUID_PATTERN.test(params.disputeId)) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'disputeId must be a valid UUID',
      };
    }
    if (params.refundType !== 'FULL' && params.refundType !== 'PARTIAL') {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'refundType must be FULL or PARTIAL',
      };
    }
    if (!(params.amount > 0)) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'amount must be a positive number',
      };
    }
    if (!params.idempotencyKey || params.idempotencyKey.trim() === '' || params.idempotencyKey.length > 128) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'idempotencyKey of 1..128 characters is required',
      };
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc('create_refund_request', {
      p_escrow_id: params.escrowId,
      p_payment_intent_id: params.paymentIntentId,
      p_refund_type: params.refundType,
      p_amount: params.amount,
      p_recipient_id: params.recipientId,
      p_idempotency_key: params.idempotencyKey,
      p_dispute_id: params.disputeId ?? null,
      p_correlation_id: params.correlationId ?? null,
    });

    return this.mapResult(data, error, 'refund_request_created');
  }

  /** Authorize a REQUESTED refund. ADMIN/SUPER_ADMIN only, enforced again inside the RPC. */
  async authorize(refundId: string, correlationId?: string): Promise<RefundOperationResult> {
    if (!UUID_PATTERN.test(refundId)) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'refundId must be a valid UUID',
      };
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc('authorize_refund_request', {
      p_refund_id: refundId,
      p_correlation_id: correlationId ?? null,
    });

    return this.mapResult(data, error, 'refund_authorized');
  }

  /** Reject a REQUESTED refund with a recorded reason. ADMIN/SUPER_ADMIN only. */
  async reject(refundId: string, reason: string, correlationId?: string): Promise<RefundOperationResult> {
    if (!UUID_PATTERN.test(refundId)) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'refundId must be a valid UUID',
      };
    }
    if (!reason || reason.trim() === '' || reason.length > 500) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'A rejection reason of 1..500 characters is required',
      };
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc('reject_refund_request', {
      p_refund_id: refundId,
      p_reason: reason.trim(),
      p_correlation_id: correlationId ?? null,
    });

    return this.mapResult(data, error, 'refund_rejected');
  }

  private mapResult(
    data: unknown,
    error: { message?: string } | null,
    fallbackAction: string,
  ): RefundOperationResult {
    if (error) {
      return {
        success: false,
        action: 'refund_operation_failed',
        fundsMoved: false,
        message: error.message ?? 'Refund operation failed',
      };
    }

    const raw = (data ?? {}) as Record<string, unknown>;
    return {
      success: raw.success === true,
      action: stringValue(raw.action) ?? fallbackAction,
      refundId: stringValue(raw.refund_id),
      refundReference: stringValue(raw.refund_reference),
      status: stringValue(raw.status),
      amount: numberValue(raw.amount),
      currency: stringValue(raw.currency),
      authorizedBy: stringValue(raw.authorized_by),
      rejectedBy: stringValue(raw.rejected_by),
      remainingRefundableBefore: numberValue(raw.remaining_refundable_before),
      remainingRefundableAfter: numberValue(raw.remaining_refundable_after),
      // Always false at this layer; the RPC is the source of truth and never moves funds.
      fundsMoved: false,
      externalExecution: stringValue(raw.external_execution),
      message: stringValue(raw.message) ?? 'Refund operation completed',
    };
  }
}

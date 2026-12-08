// NexCargo I-7.4.2 — Refund Execution Service
// Authoritative: MOD-005 §4.4, MOD-013 §4.6, PROMPT 0 v1.3 §PERMISSION RULES.
//
// This service coordinates the external refund execution lifecycle:
//   prepare → submit → accept → confirm.
//
// It never calls a production payment provider directly. Provider adapter
// invocation belongs to a future, LA-authorized activation step. The service
// records durable outbound instruction state so that submission, acceptance,
// and confirmation are auditable and recoverable.
//
// `prepare` is caller-scoped (authenticated ADMIN/SUPER_ADMIN).
// `submit` requires service_role (trusted worker context).

import { createClient } from '@/lib/supabase/server';
import { createAdminClient } from '@/infrastructure/database/supabase';

export interface RefundPrepareParams {
  refundId: string;
  provider: string;
  correlationId?: string;
}

export interface RefundSubmitParams {
  instructionId: string;
  status: 'SUBMITTED' | 'ACCEPTED' | 'FAILED' | 'REJECTED';
  providerSubmissionReference?: string | null;
  error?: string | null;
  correlationId?: string;
}

export interface RefundOperationResult {
  success: boolean;
  action: string;
  instructionId?: string;
  instructionReference?: string;
  refundId?: string;
  refundStatus?: string;
  instructionStatus?: string;
  providerSubmissionReference?: string;
  providerExecutionReference?: string;
  fundsMoved: false;
  externalExecution?: string;
  message: string;
}

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function stringValue(value: unknown): string | undefined {
  return typeof value === 'string' ? value : undefined;
}

export class RefundExecutionService {
  /** Prepare a refund outbound instruction (ADMIN/SUPER_ADMIN only). */
  async prepare(params: RefundPrepareParams): Promise<RefundOperationResult> {
    if (!UUID_PATTERN.test(params.refundId)) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'refundId must be a valid UUID',
      };
    }
    if (!params.provider || params.provider.trim() === '' || params.provider.length > 50) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'provider must be 1..50 characters',
      };
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc('prepare_refund_instruction', {
      p_refund_id: params.refundId,
      p_provider: params.provider.trim(),
      p_correlation_id: params.correlationId ?? null,
    });

    return this.mapResult(data, error, 'refund_instruction_prepared');
  }

  /**
   * Submit a refund instruction result (service_role only).
   * Called by the trusted worker after provider submission/acceptance.
   */
  async submit(params: RefundSubmitParams): Promise<RefundOperationResult> {
    if (!UUID_PATTERN.test(params.instructionId)) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'instructionId must be a valid UUID',
      };
    }
    if (
      params.status !== 'SUBMITTED' &&
      params.status !== 'ACCEPTED' &&
      params.status !== 'FAILED' &&
      params.status !== 'REJECTED'
    ) {
      return {
        success: false,
        action: 'invalid_input',
        fundsMoved: false,
        message: 'status must be SUBMITTED, ACCEPTED, FAILED or REJECTED',
      };
    }

    const supabase = await createAdminClient();
    const { data, error } = await supabase.rpc('submit_refund_execution', {
      p_instruction_id: params.instructionId,
      p_status: params.status,
      p_provider_submission_reference: params.providerSubmissionReference ?? null,
      p_error: params.error ?? null,
      p_correlation_id: params.correlationId ?? null,
    });

    return this.mapResult(data, error, 'refund_instruction_submitted');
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
      instructionId: stringValue(raw.instruction_id),
      instructionReference: stringValue(raw.instruction_reference),
      refundId: stringValue(raw.refund_id),
      refundStatus: stringValue(raw.refund_status),
      instructionStatus: stringValue(raw.instruction_status),
      providerSubmissionReference: stringValue(raw.provider_submission_reference),
      providerExecutionReference: stringValue(raw.provider_execution_reference),
      // Never true at this layer; confirmation is the only financial completion.
      fundsMoved: false,
      externalExecution: stringValue(raw.external_execution),
      message: stringValue(raw.message) ?? 'Refund operation completed',
    };
  }
}

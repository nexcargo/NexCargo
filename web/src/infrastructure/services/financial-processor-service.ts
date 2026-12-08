// NexCargo I-7 WS3 — controlled financial processor
//
// Authority: I-7 Workstream 3 (essential financial operations and recovery).
//
// This is a deliberately small, request-scoped processor. It does NOT introduce
// a worker fleet, a scheduler daemon, or a second queue:
//   * refunds     -> existing refund_outbound_instructions + submit_refund_execution()
//   * settlements -> existing settlement_requests + record_settlement_submission()
//   * reconciliation -> existing reconciliation-service + persisted exceptions
//
// Guarantees:
//   * Every claim uses a bounded lease and increments a bounded attempt counter.
//   * Exhausted attempts stay visible; they are never silently retried forever.
//   * A provider adapter is only invoked in sandbox mode. Live execution is
//     hard-disabled by provider-config, so this processor cannot move real money.
//   * Settlement EXECUTED is never set here. Only confirm_settlement_via_webhook()
//     may do that after authoritative external confirmation.
//   * Refund CONFIRMED is never set here. Only confirm_refund_via_webhook() may.

import { createAdminClient } from '@/infrastructure/database/supabase';
import { paymentProviderRegistry } from '@/infrastructure/payment-providers/provider-registry';
import { getProviderConfig } from '@/infrastructure/payment-providers/provider-config';
import type { PaymentMethodType } from '@/infrastructure/payment-providers/provider-interface';
import { loadReconciliationInputs } from '@/modules/mod-013-financial-infrastructure/domain/services/reconciliation-input-service';

const DEFAULT_LIMIT = 10;
const DEFAULT_LEASE_SECONDS = 300;

export interface FinancialProcessorOptions {
  worker?: string;
  limit?: number;
  leaseSeconds?: number;
  /** Restrict reconciliation to specific escrows (controlled run). */
  escrowIds?: string[];
  correlationId?: string;
}

export interface PhaseReport {
  claimed: number;
  completed: number;
  failed: number;
  skipped: number;
  details: string[];
}

export interface FinancialProcessorReport {
  generatedAt: string;
  worker: string;
  providerMode: string;
  liveExecutionAuthorized: boolean;
  fundsMoved: false;
  refunds: PhaseReport;
  settlements: PhaseReport;
  reconciliation: PhaseReport & { exceptionsRecorded: number };
  exhausted: { refundInstructions: number; settlementInstructions: number };
}

const emptyPhase = (): PhaseReport => ({ claimed: 0, completed: 0, failed: 0, skipped: 0, details: [] });

function messageOf(error: unknown, fallback: string): string {
  if (error && typeof error === 'object' && 'message' in error) {
    const value = (error as { message?: unknown }).message;
    if (typeof value === 'string' && value) return value;
  }
  return fallback;
}

function isSandboxOnly(): boolean {
  const config = getProviderConfig();
  return !config.liveExecutionAuthorized;
}

export class FinancialProcessorService {
  async run(options: FinancialProcessorOptions = {}): Promise<FinancialProcessorReport> {
    const supabase = createAdminClient();
    const worker = (options.worker ?? 'financial-processor').slice(0, 100);
    const limit = Math.min(Math.max(options.limit ?? DEFAULT_LIMIT, 1), 50);
    const leaseSeconds = Math.min(Math.max(options.leaseSeconds ?? DEFAULT_LEASE_SECONDS, 30), 3600);
    const providerConfig = getProviderConfig();

    const refunds = await this.processRefunds(supabase, worker, limit, leaseSeconds, options.correlationId);
    const settlements = await this.processSettlements(supabase, worker, limit, leaseSeconds, options.correlationId);
    const reconciliation = await this.runReconciliation(supabase, options);

    const { count: refundExhausted } = await supabase
      .schema('financial_schema').from('refund_outbound_instructions')
      .select('id', { count: 'exact', head: true })
      .eq('is_deleted', false)
      .in('status', ['PREPARED', 'FAILED'])
      .eq('attempts', 5);

    const { count: settlementExhausted } = await supabase
      .schema('financial_schema').from('settlement_requests')
      .select('id', { count: 'exact', head: true })
      .eq('is_deleted', false)
      .eq('submission_status', 'EXHAUSTED');

    return {
      generatedAt: new Date().toISOString(),
      worker,
      providerMode: providerConfig.effectiveMode,
      liveExecutionAuthorized: providerConfig.liveExecutionAuthorized,
      fundsMoved: false,
      refunds,
      settlements,
      reconciliation,
      exhausted: {
        refundInstructions: refundExhausted ?? 0,
        settlementInstructions: settlementExhausted ?? 0,
      },
    };
  }

  private async processRefunds(
    supabase: ReturnType<typeof createAdminClient>,
    worker: string,
    limit: number,
    leaseSeconds: number,
    correlationId?: string,
  ): Promise<PhaseReport> {
    const report = emptyPhase();
    if (!isSandboxOnly()) {
      report.details.push('Provider execution is authorized; automatic submission is disabled in this workstream.');
      return report;
    }

    const { data: claimed, error } = await supabase.rpc('claim_pending_refund_submissions', {
      p_limit: limit,
      p_worker: worker,
      p_lease_seconds: leaseSeconds,
    });
    if (error) {
      report.details.push(`claim_failed: ${messageOf(error, 'unknown error')}`);
      return report;
    }

    for (const instruction of claimed ?? []) {
      report.claimed += 1;
      const { data: refund } = await supabase
        .schema('financial_schema').from('refund_instructions')
        .select('id, payment_intent_id, amount, status')
        .eq('id', instruction.refund_id).eq('is_deleted', false).maybeSingle();

      if (!refund || refund.status !== 'AUTHORIZED' || Number(refund.amount) <= 0) {
        await supabase.rpc('submit_refund_execution', {
          p_instruction_id: instruction.id,
          p_status: 'FAILED',
          p_provider_submission_reference: null,
          p_error: `Refund ${instruction.refund_id} is not in an executable AUTHORIZED state`,
          p_correlation_id: correlationId ?? null,
        });
        report.failed += 1;
        report.details.push(`${instruction.instruction_reference}: refund not executable`);
        continue;
      }

      try {
        const adapter = paymentProviderRegistry.get(instruction.provider as PaymentMethodType);
        const response = await adapter.processRefund({
          paymentIntentId: refund.payment_intent_id,
          providerReferenceId: instruction.instruction_reference,
          amount: Number(refund.amount),
          reason: 'Authorized refund',
        });

        if (!response.success || !response.refundReferenceId) {
          const { error: submitError } = await supabase.rpc('submit_refund_execution', {
            p_instruction_id: instruction.id,
            p_status: 'FAILED',
            p_provider_submission_reference: null,
            p_error: response.message || response.error?.code || 'provider rejected refund',
            p_correlation_id: correlationId ?? null,
          });
          if (submitError) report.details.push(`${instruction.instruction_reference}: ${messageOf(submitError, 'record failed')}`);
          report.failed += 1;
          report.details.push(`${instruction.instruction_reference}: ${response.providerStatus}`);
          continue;
        }

        const { error: submitError } = await supabase.rpc('submit_refund_execution', {
          p_instruction_id: instruction.id,
          p_status: 'ACCEPTED',
          p_provider_submission_reference: response.refundReferenceId,
          p_error: null,
          p_correlation_id: correlationId ?? null,
        });
        if (submitError) {
          report.failed += 1;
          report.details.push(`${instruction.instruction_reference}: ${messageOf(submitError, 'record failed')}`);
          continue;
        }
        report.completed += 1;
        report.details.push(`${instruction.instruction_reference}: accepted by provider (awaiting webhook confirmation)`);
      } catch (adapterError) {
        await supabase.rpc('submit_refund_execution', {
          p_instruction_id: instruction.id,
          p_status: 'FAILED',
          p_provider_submission_reference: null,
          p_error: messageOf(adapterError, 'provider adapter unavailable'),
          p_correlation_id: correlationId ?? null,
        });
        report.failed += 1;
        report.details.push(`${instruction.instruction_reference}: adapter unavailable`);
      }
    }

    return report;
  }

  private async processSettlements(
    supabase: ReturnType<typeof createAdminClient>,
    worker: string,
    limit: number,
    leaseSeconds: number,
    correlationId?: string,
  ): Promise<PhaseReport> {
    const report = emptyPhase();
    if (!isSandboxOnly()) {
      report.details.push('Provider execution is authorized; automatic submission is disabled in this workstream.');
      return report;
    }

    const { data: claimed, error } = await supabase.rpc('claim_pending_settlement_submissions', {
      p_limit: limit,
      p_worker: worker,
      p_lease_seconds: leaseSeconds,
    });
    if (error) {
      report.details.push(`claim_failed: ${messageOf(error, 'unknown error')}`);
      return report;
    }

    for (const settlement of claimed ?? []) {
      report.claimed += 1;
      const { data: escrow } = await supabase
        .schema('financial_schema').from('escrow_records')
        .select('id, contract_id, amount, currency')
        .eq('id', settlement.escrow_id).eq('is_deleted', false).maybeSingle();

      const payee = await this.resolvePayee(supabase, escrow?.contract_id ?? null);
      if (!escrow || !payee) {
        await supabase.rpc('record_settlement_submission', {
          p_settlement_id: settlement.id,
          p_status: 'FAILED',
          p_provider_submission_reference: null,
          p_error: !escrow ? 'escrow not found' : 'settlement payee could not be resolved',
          p_correlation_id: correlationId ?? null,
        });
        report.failed += 1;
        report.details.push(`${settlement.id}: payee or escrow unresolved`);
        continue;
      }

      try {
        const adapter = paymentProviderRegistry.get('BANK_TRANSFER');
        const response = await adapter.executeSettlement({
          escrowId: escrow.id,
          payerReferenceId: settlement.created_by ?? 'PLATFORM_ESCROW',
          payeeReferenceId: payee,
          amount: Number(settlement.authoritative_amount ?? settlement.settlement_amount),
          currency: escrow.currency ?? 'MZN',
          purpose: settlement.settlement_type === 'MILESTONE' ? 'MILESTONE_RELEASE' : 'FULL_RELEASE',
        });

        if (!response.success || !response.settlementReferenceId) {
          const { error: recordError } = await supabase.rpc('record_settlement_submission', {
            p_settlement_id: settlement.id,
            p_status: 'FAILED',
            p_provider_submission_reference: null,
            p_error: response.message || 'provider rejected settlement instruction',
            p_correlation_id: correlationId ?? null,
          });
          if (recordError) report.details.push(`${settlement.id}: ${messageOf(recordError, 'record failed')}`);
          report.failed += 1;
          report.details.push(`${settlement.id}: ${response.providerStatus}`);
          continue;
        }

        const { error: recordError } = await supabase.rpc('record_settlement_submission', {
          p_settlement_id: settlement.id,
          p_status: 'SUBMITTED',
          p_provider_submission_reference: response.settlementReferenceId,
          p_error: null,
          p_correlation_id: correlationId ?? null,
        });
        if (recordError) {
          report.failed += 1;
          report.details.push(`${settlement.id}: ${messageOf(recordError, 'record failed')}`);
          continue;
        }
        report.completed += 1;
        report.details.push(`${settlement.id}: submitted (awaiting webhook confirmation)`);
      } catch (adapterError) {
        await supabase.rpc('record_settlement_submission', {
          p_settlement_id: settlement.id,
          p_status: 'FAILED',
          p_provider_submission_reference: null,
          p_error: messageOf(adapterError, 'provider adapter unavailable'),
          p_correlation_id: correlationId ?? null,
        });
        report.failed += 1;
        report.details.push(`${settlement.id}: adapter unavailable`);
      }
    }

    return report;
  }

  private async resolvePayee(
    supabase: ReturnType<typeof createAdminClient>,
    contractId: string | null,
  ): Promise<string | null> {
    if (!contractId) return null;
    const { data: contract } = await supabase
      .schema('logistics_schema').from('contracts').select('booking_id')
      .eq('id', contractId).eq('is_deleted', false).maybeSingle();
    if (!contract?.booking_id) return null;
    const { data: booking } = await supabase
      .schema('logistics_schema').from('bookings').select('transporter_id')
      .eq('id', contract.booking_id).eq('is_deleted', false).maybeSingle();
    return booking?.transporter_id ?? null;
  }

  private async runReconciliation(
    supabase: ReturnType<typeof createAdminClient>,
    options: FinancialProcessorOptions,
  ): Promise<PhaseReport & { exceptionsRecorded: number }> {
    const report = { ...emptyPhase(), exceptionsRecorded: 0 };
    let escrowIds = options.escrowIds ?? [];

    if (escrowIds.length === 0) {
      const { data: escrows, error } = await supabase
        .schema('financial_schema').from('escrow_records')
        .select('id, state')
        .eq('is_deleted', false)
        .not('state', 'in', '(RELEASED,PARTIAL_RELEASE,ESCROW_CLOSED)')
        .order('updated_at', { ascending: false })
        .limit(Math.min(Math.max(options.limit ?? 25, 1), 50));
      if (error) {
        report.details.push(`escrow_query_failed: ${messageOf(error, 'unknown error')}`);
        return report;
      }
      escrowIds = (escrows ?? []).map((e: { id: string }) => e.id);
    }

    for (const escrowId of escrowIds) {
      report.claimed += 1;
      const loaded = await loadReconciliationInputs(supabase, escrowId);
      if (!loaded.ok) {
        if (loaded.notFound) report.skipped += 1;
        else { report.failed += 1; report.details.push(`${escrowId}: ${loaded.message}`); }
        continue;
      }

      const { result } = loaded.data;
      const mismatches = result.mismatches ?? [];
      for (const mismatch of mismatches) {
        const fingerprint = `${mismatch.type}:${mismatch.referenceId ?? 'escrow'}`;
        const { error } = await supabase.rpc('record_reconciliation_exception', {
          p_escrow_id: escrowId,
          p_exception_type: mismatch.type,
          p_fingerprint: fingerprint,
          p_details: {
            description: mismatch.description,
            expected: mismatch.expected ?? null,
            actual: mismatch.actual ?? null,
            currency: mismatch.currency ?? null,
            referenceId: mismatch.referenceId ?? null,
            alignment: result.alignment,
          },
          p_severity: mismatch.type === 'CONSERVATION_MISMATCH' ? 'CRITICAL' : 'HIGH',
          p_correlation_id: options.correlationId ?? null,
        });
        if (error) {
          report.failed += 1;
          report.details.push(`${escrowId}: exception record failed (${messageOf(error, 'unknown')})`);
        } else {
          report.exceptionsRecorded += 1;
        }
      }

      if (result.pendingInstructionCount > 0) {
        await supabase.rpc('record_reconciliation_exception', {
          p_escrow_id: escrowId,
          p_exception_type: 'MISSING_CONFIRMATION',
          p_fingerprint: `MISSING_CONFIRMATION:${result.pendingInstructionCount}`,
          p_details: {
            description: `${result.pendingInstructionCount} instruction(s) await authoritative external confirmation`,
            pendingInstructionCount: result.pendingInstructionCount,
          },
          p_severity: 'MEDIUM',
          p_correlation_id: options.correlationId ?? null,
        });
        report.exceptionsRecorded += 1;
      }

      report.completed += 1;
    }

    return report;
  }
}

export const financialProcessor = new FinancialProcessorService();

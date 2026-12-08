// NexCargo Settlement Execution Service — C4 Financial Execution
// Authoritative: MOD-013 §4.3 (SettlementRequestObject), §5.5 (Financial Flow State Machine)
// ESS-001F §6 (Settlement Engine), §7 (Ledger Immutability)
// Executes settlement requests with authoritative amount derivation,
// platform fee calculation, and immutable ledger entry generation.

import { createClient } from '@/lib/supabase/server';
import { createAdminClient } from '@/infrastructure/database/supabase';

export interface SettlementExecutionParams {
  settlementId: string;
  userId: string;
  correlationId?: string;
}

export interface SettlementExecutionResult {
  success: boolean;
  action: string;
  settlementId?: string;
  escrowId?: string;
  shipperId: string;
  authoritativeAmount?: number;
  platformFee?: number;
  transporterPayout?: number;
  currency?: string;
  feePercentage?: number;
  escrowStateAfter?: string;
  transactionReference?: string;
  instructionReference?: string;
  ledgerEntriesCreated?: number;
  ledgerStatus?: string;
  fundsMoved?: boolean;
  externalExecution?: string;
  awaitingConfirmation?: boolean;
  remainingBalanceBefore?: number;
  message: string;
}

/** Valid trigger events per migration 007 CHECK constraint */
const VALID_TRIGGER_EVENTS = ['PICKUP_CONFIRMED', 'BORDER_CROSSING', 'DELIVERY_CONFIRMED', 'POD_APPROVED'];

/** Valid settlement types. I-7.4.1: REFUND is a dedicated workflow, not a settlement. */
const VALID_SETTLEMENT_TYPES = ['FULL', 'MILESTONE'];

export class SettlementExecutionService {
  /**
   * Execute a settlement request.
   - Uses authoritative amounts from escrow/contract records
   - Calculates platform fee/commission from configured percentage
   - Creates immutable double-entry ledger entries
   - Advances escrow state
   - Idempotent: prevents duplicate settlement
   */
  async execute(params: SettlementExecutionParams): Promise<SettlementExecutionResult> {
    // Step 1: Verify settlement request exists and is approved/pending
    const supabase = await createClient();
    const { data: settlement, error: fetchError } = await supabase
      .schema('financial_schema')
      .from('settlement_requests')
      .select('id, escrow_id, approval_status, settlement_type, settlement_amount, trigger_event')
      .eq('id', params.settlementId)
      .eq('is_deleted', false)
      .single();

    if (fetchError || !settlement) {
      return {
        success: false,
        action: 'settlement_not_found',
        shipperId: '',
        message: `Settlement request not found: ${params.settlementId}`,
      };
    }

    // Validate approval status — only APPROVED settlements may be instructed.
    // PENDING must be explicitly approved via approve_settlement() SECDEF.
    // EXECUTED is allowed through so the RPC can return the confirmed outcome
    // idempotently instead of reporting a spurious failure.
    if (settlement.approval_status !== 'APPROVED' && settlement.approval_status !== 'EXECUTED') {
      return {
        success: false,
        action: 'settlement_not_approved',
        shipperId: '',
        message: `Settlement must be APPROVED before instruction, got: ${settlement.approval_status}`,
      };
    }

    // I-7.4.1: a REFUND settlement record must never reach the settlement instruction path.
    if (settlement.settlement_type === 'REFUND') {
      return {
        success: false,
        action: 'refund_not_settlement',
        shipperId: '',
        message: 'REFUND is not a settlement type; use the dedicated refund workflow.',
      };
    }

    // Validate settlement type
    if (!VALID_SETTLEMENT_TYPES.includes(settlement.settlement_type)) {
      return {
        success: false,
        action: 'invalid_settlement_type',
        shipperId: '',
        message: `Invalid settlement type: ${settlement.settlement_type}`,
      };
    }

    // Validate trigger event
    if (!VALID_TRIGGER_EVENTS.includes(settlement.trigger_event)) {
      return {
        success: false,
        action: 'invalid_trigger_event',
        shipperId: '',
        message: `Invalid trigger event: ${settlement.trigger_event}`,
      };
    }

    // Contract completion precondition (D-I6-02 / I-6.1)
    // Settlement execution is only permitted when the associated contract has been
    // completed following valid delivery confirmation and verified POD.
    // Fail closed: a missing escrow, missing contract linkage, or query error must
    // never fall through to execute_settlement().
    const { data: escrowRow, error: escrowError } = await supabase
      .schema('financial_schema')
      .from('escrow_records')
      .select('id, contract_id')
      .eq('id', settlement.escrow_id)
      .eq('is_deleted', false)
      .maybeSingle();

    if (escrowError || !escrowRow?.contract_id) {
      return {
        success: false,
        action: 'contract_not_completed',
        shipperId: '',
        message: escrowError
          ? `Unable to resolve escrow ${settlement.escrow_id}: ${escrowError.message}`
          : `Settlement escrow ${settlement.escrow_id} has no associated contract; execution refused`,
      };
    }

    const { data: contractRow, error: contractError } = await supabase
      .schema('logistics_schema')
      .from('contracts')
      .select('id, acceptance_status')
      .eq('id', escrowRow.contract_id)
      .eq('is_deleted', false)
      .maybeSingle();

    if (contractError || !contractRow) {
      return {
        success: false,
        action: 'contract_not_completed',
        shipperId: '',
        message: contractError
          ? `Unable to resolve contract ${escrowRow.contract_id}: ${contractError.message}`
          : `Contract ${escrowRow.contract_id} not found; settlement execution refused`,
      };
    }

    if (contractRow.acceptance_status !== 'COMPLETED') {
      return {
        success: false,
        action: 'contract_not_completed',
        shipperId: '',
        message: `Settlement execution requires contract COMPLETED, got: ${contractRow.acceptance_status}`,
      };
    }

    // Step 2: Call SECDEF function for atomic settlement execution
    const { data, error } = await supabase.rpc('execute_settlement', {
      p_settlement_id: params.settlementId,
      p_correlation_id: params.correlationId || null,
    });

    if (error) {
      const errMsg = error.message;

      // Map specific errors to structured responses
      if (errMsg.includes('SETTLEMENT_EXCEEDS_ESCROW')) {
        return {
          success: false,
          action: 'settlement_exceeds_escrow',
          shipperId: '',
          message: errMsg,
        };
      }

      if (errMsg.includes('NEGATIVE_PAYOUT')) {
        return {
          success: false,
          action: 'negative_payout',
          shipperId: '',
          message: errMsg,
        };
      }

      if (errMsg.includes('UNAUTHORIZED')) {
        return {
          success: false,
          action: 'unauthorized',
          shipperId: '',
          message: 'Unauthorized: no authenticated user in SECDEF context',
        };
      }

      if (errMsg.includes('CONTRACT_NOT_COMPLETED')) {
        return {
          success: false,
          action: 'contract_not_completed',
          shipperId: '',
          message: errMsg,
        };
      }

      throw new Error(`Settlement execution failed: ${errMsg}`);
    }

    // The RPC returns snake_case jsonb. Map it explicitly so callers never treat
    // an instruction as a completed movement.
    const raw = (data ?? {}) as Record<string, unknown>;
    return {
      success: raw.success === true,
      action: String(raw.action ?? 'settlement_instruction_issued'),
      settlementId: raw.settlement_id ? String(raw.settlement_id) : undefined,
      escrowId: raw.escrow_id ? String(raw.escrow_id) : undefined,
      shipperId: String(raw.shipper_id ?? ''),
      authoritativeAmount: Number(raw.authoritative_amount ?? 0) || undefined,
      platformFee: Number(raw.platform_fee ?? 0) || undefined,
      transporterPayout: Number(raw.transporter_payout ?? 0) || undefined,
      currency: raw.currency ? String(raw.currency) : undefined,
      feePercentage: Number(raw.fee_percentage ?? 0) || undefined,
      escrowStateAfter: raw.escrow_state_after ? String(raw.escrow_state_after) : undefined,
      transactionReference: raw.transaction_reference ? String(raw.transaction_reference) : undefined,
      instructionReference: raw.instruction_reference ? String(raw.instruction_reference) : undefined,
      ledgerEntriesCreated: Number(raw.ledger_entries_created ?? 0) || undefined,
      ledgerStatus: raw.ledger_status ? String(raw.ledger_status) : undefined,
      fundsMoved: raw.funds_moved === true,
      externalExecution: raw.external_execution ? String(raw.external_execution) : undefined,
      awaitingConfirmation: raw.awaiting_confirmation === true,
      remainingBalanceBefore: Number(raw.remaining_balance_before ?? 0) || undefined,
      message: String(raw.message ?? 'Settlement instruction issued.'),
    };
  }

  /**
   * Approve a settlement request (Super Admin only).
   - Transitions PENDING → APPROVED.
   - Idempotent: already-approved settlements return without side effects.
   */
  async approveRequest(settlementId: string, userId: string, correlationId?: string): Promise<{ success: boolean; message: string; approvalStatus?: string }> {
    const supabase = await createClient();
    const { data, error } = await supabase.rpc('approve_settlement', {
      p_settlement_id: settlementId,
      p_correlation_id: correlationId || null,
    });

    if (error) {
      const errMsg = error.message;

      if (errMsg.includes('UNAUTHORIZED')) {
        return { success: false, message: 'Unauthorized: no authenticated user in SECDEF context' };
      }

      if (errMsg.includes('ACCESS_DENIED_APPROVAL')) {
        return { success: false, message: 'Only SUPER_ADMIN may approve settlement requests' };
      }

      if (errMsg.includes('SETTLEMENT_NOT_FOUND')) {
        return { success: false, message: `Settlement request not found: ${settlementId}` };
      }

      throw new Error(`Settlement approval failed: ${errMsg}`);
    }

    return {
      success: true,
      message: 'Settlement approved successfully',
      approvalStatus: 'APPROVED',
    };
  }

  /**
   * Create a settlement request.
   - Validates escrow state
   - Derives authoritative amount (never trusts client input for final calculation)
   - Creates settlement request record
   */
  async createRequest(params: {
    escrowId: string;
    triggerEvent: string;
    settlementType: 'FULL' | 'MILESTONE';
    settlementAmount: number;
    userId: string;
    correlationId?: string;
  }): Promise<{ success: boolean; settlementId?: string; message: string }> {
    // Validate trigger event
    if (!VALID_TRIGGER_EVENTS.includes(params.triggerEvent)) {
      return {
        success: false,
        message: `Invalid trigger event: ${params.triggerEvent}. Allowed: ${VALID_TRIGGER_EVENTS.join(', ')}`,
      };
    }

    // Validate settlement type
    if (!VALID_SETTLEMENT_TYPES.includes(params.settlementType)) {
      return {
        success: false,
        message: `Invalid settlement type: ${params.settlementType}`,
      };
    }

    // Get current escrow state
    const adminClient = createAdminClient();
    const { data: escrow, error: escrowError } = await adminClient
      .schema('financial_schema')
      .from('escrow_records')
      .select('id, state, amount, currency')
      .eq('id', params.escrowId)
      .eq('is_deleted', false)
      .single();

    if (escrowError || !escrow) {
      return { success: false, message: 'Escrow not found' };
    }

    // Validate escrow state can accept settlement. DISPUTE_HOLD is allowed here
    // only because the RPC further requires ADMIN/SUPER_ADMIN and a recorded
    // financial dispute decision; it still does not release any funds.
    const validStates = ['FUNDS_LOCKED', 'RELEASE_ELIGIBLE', 'PARTIAL_RELEASE', 'DISPUTE_HOLD'];
    if (!validStates.includes(escrow.state)) {
      return {
        success: false,
        message: `Escrow must be in ${validStates.join(' or ')}, got: ${escrow.state}`,
      };
    }

    // For MILESTONE/REFUND, validate amount does not exceed escrow amount
    if (params.settlementType !== 'FULL' && params.settlementAmount > Number(escrow.amount)) {
      return {
        success: false,
        message: `Settlement amount ${params.settlementAmount} exceeds escrow amount ${escrow.amount}`,
      };
    }

    // Create settlement request via RPC (authorizes and validates server-side).
    // The RPC is provided by migration 080; no service-role fallback is used.
    const supabase = await createClient();
    const { data: result, error: insertError } = await supabase.rpc('create_settlement_request', {
      p_escrow_id: params.escrowId,
      p_trigger_event: params.triggerEvent,
      p_settlement_type: params.settlementType,
      p_settlement_amount: params.settlementAmount,
      p_correlation_id: params.correlationId || null,
    });

    if (insertError) {
      return { success: false, message: `Settlement request creation failed: ${insertError.message}` };
    }

    return {
      success: true,
      settlementId: String(result?.settlementId ?? ''),
      message: 'Settlement request created and ready for approval and instruction',
    };
  }
}

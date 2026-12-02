// NexCargo Payment Initiation Service — C4 Financial Execution
// Authoritative: MOD-005 §4.2 (Payment Intent), ESS-001F §4 (Payment Channels)
// Creates payment intents, invokes provider adapters, manages idempotency.
// Amount and currency are derived from escrow records — never trusted from client input.

import type { PaymentMethodType } from '@/infrastructure/payment-providers';
import { paymentProviderRegistry } from '@/infrastructure/payment-providers';
import { EscrowService } from './escrow-service';

export interface PaymentInitiationParams {
  escrowId: string;
  paymentMethod: PaymentMethodType;
  customerIdentifier: string;
  userId: string;
  correlationId?: string;
}

export interface PaymentInitiationResult {
  success: boolean;
  action: string;
  paymentIntentId?: string;
  providerReferenceId?: string;
  amount: number;
  currency: string;
  status: string;
  message: string;
  /** True when the authoritative payment intent exists (created or pre-existing). */
  intentCreated?: boolean;
  /** True only when the provider accepted the initiation request. */
  providerAccepted?: boolean;
  /** Initiation never confirms a payment; always false here. */
  confirmed?: boolean;
  /** Safe hint for the caller. No automatic retry is ever performed. */
  retryable?: boolean;
  /** Suggested HTTP status for the API route. */
  httpStatus?: number;
}

function isTimeoutError(error: unknown): boolean {
  if (!error || typeof error !== 'object') return false;
  const candidate = error as { name?: unknown; code?: unknown; message?: unknown };
  if (candidate.name === 'AbortError' || candidate.name === 'TimeoutError') return true;
  if (candidate.code === 'ETIMEDOUT' || candidate.code === 'UND_ERR_CONNECT_TIMEOUT') return true;
  return typeof candidate.message === 'string' && /timed?\s*out|timeout/i.test(candidate.message);
}

export class PaymentInitiationService {
  private escrowService = new EscrowService();

  /**
   * Initiate a payment for an escrow record.
   * - Derives amount/currency from escrow (authoritative)
   * - Creates payment intent via SECDEF RPC
   * - Invokes provider adapter for execution
   * - Returns meaningful payment status
   */
  async initiate(params: PaymentInitiationParams): Promise<PaymentInitiationResult> {
    // User-scoped client: the escrow pre-read must run under RLS so an
    // unauthorised caller cannot probe another tenant's escrow state/amount.
    const supabase = await import('@/lib/supabase/server').then(m => m.createClient());

    // Step 1: Verify escrow is ready for payment (RLS-scoped)
    const escrowVerification = await this.escrowService.verifyForPaymentInitiation(
      params.escrowId,
      supabase,
    );

    if (!escrowVerification.exists) {
      return {
        success: false,
        action: 'escrow_not_found',
        amount: 0,
        currency: '',
        status: 'FAILED',
        message: 'Escrow not found or not accessible.',
        intentCreated: false,
        providerAccepted: false,
        confirmed: false,
        retryable: false,
        httpStatus: 400,
      };
    }

    if (escrowVerification.state !== 'PENDING_CREATION' && escrowVerification.state !== 'FUNDS_INITIATED') {
      return {
        success: false,
        action: 'escrow_not_ready',
        amount: 0,
        currency: '',
        status: 'FAILED',
        message: `Escrow is in state ${escrowVerification.state}, cannot initiate payment`,
        intentCreated: false,
        providerAccepted: false,
        confirmed: false,
        retryable: false,
        httpStatus: 400,
      };
    }

    // Step 2: Create payment intent via SECDEF (derives authoritative amount)
    const { data: intentData, error: intentError } = await supabase.rpc('initiate_payment_intent', {
      p_escrow_id: params.escrowId,
      p_payment_method: params.paymentMethod,
      p_correlation_id: params.correlationId || null,
    });

    if (intentError) {
      const rpcMessage = intentError.message || '';
      console.error('[PaymentInitiation] initiate_payment_intent failed:', rpcMessage);

      // Access denial is deliberately indistinguishable from not-found so a
      // caller cannot confirm existence of another tenant's escrow.
      if (/ACCESS_DENIED/i.test(rpcMessage)) {
        return {
          success: false,
          action: 'escrow_not_found',
          amount: 0,
          currency: '',
          status: 'FAILED',
          message: 'Escrow not found or not accessible.',
          intentCreated: false,
          providerAccepted: false,
          confirmed: false,
          retryable: false,
          httpStatus: 400,
        };
      }

      if (/ESCROW_NOT_READY/i.test(rpcMessage)) {
        return {
          success: false,
          action: 'escrow_not_ready',
          amount: 0,
          currency: '',
          status: 'FAILED',
          message: 'Escrow is not ready for payment initiation.',
          intentCreated: false,
          providerAccepted: false,
          confirmed: false,
          retryable: false,
          httpStatus: 400,
        };
      }

      return {
        success: false,
        action: 'intent_creation_failed',
        amount: 0,
        currency: '',
        status: 'FAILED',
        message: 'Payment intent could not be created.',
        intentCreated: false,
        providerAccepted: false,
        confirmed: false,
        retryable: false,
        httpStatus: 500,
      };
    }

    const result = intentData as Record<string, unknown>;
    const paymentIntentId = String(result.payment_intent_id ?? '');
    const intentAction = String(result.action ?? '');
    const authoritativeAmount = Number(result.amount ?? escrowVerification.amount);
    const authoritativeCurrency = String(result.currency ?? escrowVerification.currency);

    if (!paymentIntentId) {
      return {
        success: false,
        action: 'intent_creation_failed',
        amount: 0,
        currency: '',
        status: 'FAILED',
        message: 'Payment intent could not be created.',
        intentCreated: false,
        providerAccepted: false,
        confirmed: false,
        retryable: false,
        httpStatus: 500,
      };
    }

    // Migration 082 returns existing intents as a SUCCESS result, not an error.
    // Never re-invoke the provider for an intent that already exists: doing so
    // could create a duplicate provider transaction.
    if (intentAction === 'existing_payment_intent') {
      return {
        success: true,
        action: 'existing_payment_intent',
        paymentIntentId,
        amount: authoritativeAmount,
        currency: authoritativeCurrency,
        status: String(result.status ?? 'INITIATED'),
        message: 'Active payment intent already exists for this escrow',
        intentCreated: true,
        providerAccepted: false,
        confirmed: false,
        retryable: false,
        httpStatus: 200,
      };
    }

    // Step 3: Invoke provider adapter
    const provider = paymentProviderRegistry.get(params.paymentMethod as PaymentMethodType);

    try {
      const providerResponse = await provider.initiatePayment({
        paymentIntentId,
        amount: authoritativeAmount,
        currency: authoritativeCurrency,
        paymentMethod: params.paymentMethod as PaymentMethodType,
        customerIdentifier: params.customerIdentifier,
        callbackUrl: `${process.env.NEXT_PUBLIC_APP_URL || ''}/api/webhooks/payment`,
        metadata: {
          escrowId: params.escrowId,
          userId: params.userId,
          correlationId: params.correlationId,
        },
      });

      if (!providerResponse.success) {
        return {
          success: false,
          action: 'provider_initiation_failed',
          paymentIntentId,
          amount: authoritativeAmount,
          currency: authoritativeCurrency,
          status: 'FAILED',
          message: 'Provider rejected the payment initiation request.',
          intentCreated: true,
          providerAccepted: false,
          confirmed: false,
          retryable: false,
          httpStatus: 502,
        };
      }

      return {
        success: true,
        action: 'payment_initiated',
        paymentIntentId,
        providerReferenceId: providerResponse.providerReferenceId || undefined,
        amount: authoritativeAmount,
        currency: authoritativeCurrency,
        status: 'INITIATED',
        message: 'Payment initiation accepted by the provider. Awaiting confirmation.',
        intentCreated: true,
        providerAccepted: true,
        confirmed: false,
        retryable: false,
        httpStatus: 201,
      };
    } catch (error) {
      // The intent exists, but the provider outcome is unknown. This is NOT a
      // successful initiation. Never retry automatically: the caller must first
      // query the provider status to avoid creating a duplicate transaction.
      const timedOut = isTimeoutError(error);
      return {
        success: false,
        action: timedOut ? 'provider_initiation_timeout' : 'provider_initiation_error',
        paymentIntentId,
        amount: authoritativeAmount,
        currency: authoritativeCurrency,
        status: 'PENDING',
        message: timedOut
          ? 'Payment intent created, but the provider did not respond in time. Confirm the provider status before retrying.'
          : 'Payment intent created, but provider initiation failed. Confirm the provider status before retrying.',
        intentCreated: true,
        providerAccepted: false,
        confirmed: false,
        retryable: true,
        httpStatus: timedOut ? 504 : 502,
      };
    }
  }

  /**
   * Query payment status by intent ID.
   */
  async getStatus(paymentIntentId: string): Promise<{
    success: boolean;
    paymentIntentId: string;
    status: string;
    amount: number;
    currency: string;
    providerReferenceId?: string;
    confirmedAt?: string;
    failureReason?: string;
    message: string;
  }> {
    const supabase = await import('@/lib/supabase/server').then(m => m.createClient());
    const { data: intent, error } = await supabase
      .schema('financial_schema')
      .from('payment_intents')
      .select('id, escrow_id, amount, currency, status, provider_reference_id, external_transaction_ref, failure_reason, created_at')
      .eq('id', paymentIntentId)
      .eq('is_deleted', false)
      .single();

    if (error || !intent) {
      return {
        success: false,
        paymentIntentId,
        status: 'NOT_FOUND',
        amount: 0,
        currency: '',
        message: 'Payment intent not found',
      };
    }

    return {
      success: true,
      paymentIntentId: intent.id,
      status: intent.status,
      amount: Number(intent.amount),
      currency: intent.currency,
      providerReferenceId: intent.provider_reference_id || undefined,
      confirmedAt: intent.created_at,
      failureReason: intent.failure_reason || undefined,
      message: `Payment ${intent.status.toLowerCase()} for ${intent.amount} ${intent.currency}`,
    };
  }
}

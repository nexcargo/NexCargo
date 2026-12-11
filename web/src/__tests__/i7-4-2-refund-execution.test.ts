// I-7.4.2 — Refund Execution & External Confirmation
// Static migration guards + application-layer unit tests.
//
// Database-enforced outcomes (RLS, amount validation, idempotency, concurrency)
// were verified separately against the development project in rolled-back
// transactions.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { evaluateRBAC } from '@/modules/mod-001-marketplace/infrastructure/integrations/integration-wiring';

const read = (relative: string) => readFileSync(resolve(process.cwd(), relative), 'utf8');

const m091 = read('src/infrastructure/migrations/091_i742_refund_outbound_instructions.sql');
const m092 = read('src/infrastructure/migrations/092_i742_refund_external_confirmation.sql');
const m093 = read('src/infrastructure/migrations/093_i742_refund_confirm_idempotency.sql');
const execService = read('src/infrastructure/services/refund-execution-service.ts');
const prepareRoute = read('src/app/api/refunds/[id]/prepare/route.ts');
const webhookRoute = read('src/app/api/webhooks/refunds/route.ts');

describe('I-7.4.2 — outbound instruction table', () => {
  it('creates financial_schema.refund_outbound_instructions with real foreign key', () => {
    expect(m091).toContain('CREATE TABLE financial_schema.refund_outbound_instructions');
    expect(m091).toContain('REFERENCES financial_schema.refund_instructions(id)');
  });

  it('defines distinct lifecycle statuses', () => {
    for (const status of ['PREPARED', 'SUBMITTED', 'ACCEPTED', 'CONFIRMED', 'FAILED', 'REJECTED']) {
      expect(m091).toContain(`'${status}'`);
    }
  });

  it('enforces attempt tracking and bounded retries', () => {
    expect(m091).toContain('attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0)');
    expect(m091).toContain('max_attempts INTEGER NOT NULL DEFAULT 5 CHECK (max_attempts BETWEEN 1 AND 20)');
    expect(m091).toContain('next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT now()');
  });

  it('distinguishes provider submission reference from execution reference', () => {
    expect(m091).toContain('provider_submission_reference VARCHAR(255)');
    expect(m091).toContain('provider_execution_reference VARCHAR(255)');
  });

  it('has unique active-per-refund index and provider reference dedup', () => {
    expect(m091).toContain('idx_refund_outbound_instructions_one_active_per_refund');
    expect(m091).toContain('idx_refund_outbound_instructions_provider_submission_ref');
    expect(m091).toContain('idx_refund_outbound_instructions_provider_execution_ref');
  });

  it('enables RLS and grants no direct access', () => {
    expect(m091).toContain('ENABLE ROW LEVEL SECURITY');
    expect(m091).toContain('REVOKE ALL ON TABLE financial_schema.refund_outbound_instructions FROM authenticated;');
    expect(m091).not.toContain('GRANT SELECT ON TABLE financial_schema.refund_outbound_instructions');
    expect(m091).not.toContain('GRANT INSERT ON TABLE financial_schema.refund_outbound_instructions');
    expect(m091).not.toContain('GRANT UPDATE ON TABLE financial_schema.refund_outbound_instructions');
    expect(m091).not.toContain('GRANT DELETE ON TABLE financial_schema.refund_outbound_instructions');
  });

  it('attaches the financial audit trigger', () => {
    expect(m091).toContain('trg_refund_outbound_instructions_financial_audit');
    expect(m091).toContain('financial_schema.audit_financial_change()');
  });
});

describe('I-7.4.2 — prepare RPC (ADMIN/SUPER_ADMIN)', () => {
  it('is SECDEF with pinned search_path and authenticated-only grant', () => {
    expect(m091).toContain('CREATE OR REPLACE FUNCTION public.prepare_refund_instruction');
    expect(m091).toContain('SECURITY DEFINER');
    expect(m091).toContain("SET search_path TO 'pg_catalog', 'public'");
    expect(m091).toContain("GRANT EXECUTE ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) TO authenticated;");
    expect(m091).toContain("REVOKE ALL ON FUNCTION public.prepare_refund_instruction(UUID, VARCHAR, UUID) FROM service_role;");
  });

  it('keeps refund status AUTHORIZED and instruction PREPARED', () => {
    expect(m091).toContain("v_refund.status <> 'AUTHORIZED'");
    expect(m091).toContain("'PREPARED'");
    expect(m091).toContain("'funds_moved', FALSE");
    expect(m091).toContain("'external_execution', 'NOT_SUBMITTED'");
  });

  it('is idempotent on existing active instruction', () => {
    expect(m091).toContain('refund_instruction_exists');
    expect(m091).toContain("status IN ('PREPARED', 'SUBMITTED', 'ACCEPTED')");
  });
});

describe('I-7.4.2 — submit RPC (service_role)', () => {
  it('is service_role-only', () => {
    expect(m091).toContain('CREATE OR REPLACE FUNCTION public.submit_refund_execution');
    expect(m091).toContain("IF COALESCE(auth.role(), '') <> 'service_role' THEN");
    expect(m091).toContain("GRANT EXECUTE ON FUNCTION public.submit_refund_execution(UUID, VARCHAR, VARCHAR, TEXT, UUID) TO service_role;");
    expect(m091).toContain("REVOKE ALL ON FUNCTION public.submit_refund_execution(UUID, VARCHAR, VARCHAR, TEXT, UUID) FROM authenticated;");
  });

  it('transitions PREPARED/SUBMITTED to SUBMITTED/ACCEPTED/FAILED/REJECTED', () => {
    expect(m091).toContain("v_instruction.status <> 'PREPARED' AND v_instruction.status <> 'SUBMITTED'");
    expect(m091).toContain("v_status NOT IN ('SUBMITTED', 'ACCEPTED', 'FAILED', 'REJECTED')");
  });

  it('ACCEPTED moves refund to AWAITING_EXTERNAL_CONFIRMATION without moving funds', () => {
    expect(m091).toContain("status = 'AWAITING_EXTERNAL_CONFIRMATION'");
    expect(m091).toContain("'funds_moved', FALSE");
    expect(m091).toContain("'external_execution', 'PROVIDER_ACCEPTED'");
  });
});

describe('I-7.4.2 — confirm RPC (service_role)', () => {
  it('is service_role-only and validates amount/currency/recipient', () => {
    expect(m092).toContain('CREATE OR REPLACE FUNCTION public.confirm_refund_via_webhook');
    expect(m092).toContain("IF COALESCE(auth.role(), '') <> 'service_role' THEN");
    expect(m092).toContain('CONFIRMED_AMOUNT_MISMATCH');
    expect(m092).toContain('CONFIRMED_CURRENCY_MISMATCH');
    expect(m092).toContain('CONFIRMED_RECIPIENT_MISMATCH');
  });

  it('requires ACCEPTED instruction and AWAITING_EXTERNAL_CONFIRMATION refund', () => {
    expect(m092).toContain("v_instruction.status <> 'ACCEPTED'");
    expect(m092).toContain("v_refund.status <> 'AWAITING_EXTERNAL_CONFIRMATION'");
  });

  it('moves to CONFIRMED with external confirmation fields', () => {
    expect(m092).toContain("status = 'CONFIRMED'");
    expect(m092).toContain("external_confirmation_status = 'CONFIRMED'");
    expect(m092).toContain('confirmed_at = now()');
    expect(m092).toContain("'funds_moved', TRUE");
    expect(m092).toContain("'external_execution', 'PROVIDER_CONFIRMED'");
  });

  it('rejects provider reference substitution on confirmed refunds', () => {
    expect(m092).toContain('PROVIDER_REFERENCE_MISMATCH');
    expect(m093).toContain('provider_execution_reference IS DISTINCT FROM v_provider_ref');
  });
});

describe('I-7.4.2 — idempotency (migration 093)', () => {
  it('returns idempotent success for already-CONFIRMED refunds', () => {
    expect(m093).toContain("v_refund.status = 'CONFIRMED'");
    expect(m093).toContain('refund_already_confirmed');
    expect(m093).toContain('PROVIDER_REFERENCE_MISMATCH');
  });

  it('prevents state regression after confirmation', () => {
    expect(m091).toContain("v_instruction.status <> 'PREPARED' AND v_instruction.status <> 'SUBMITTED'");
    expect(m093).toContain("v_refund.status = 'CONFIRMED'");
  });
});

describe('I-7.4.2 — RBAC excludes MODERATOR from all refund actions', () => {
  for (const action of ['refund_prepare', 'refund_submit', 'refund_authorize', 'refund_reject', 'refund_request', 'refund_read']) {
    it(`${action}: MODERATOR denied`, () => {
      expect(evaluateRBAC('MODERATOR', action, action).permitted).toBe(false);
    });
    it(`${action}: ADMIN/SUPER_ADMIN permitted`, () => {
      expect(evaluateRBAC('ADMIN', action, action).permitted).toBe(true);
      expect(evaluateRBAC('SUPER_ADMIN', action, action).permitted).toBe(true);
    });
  }
});

describe('I-7.4.2 — execution service writes only through authority RPCs', () => {
  it('calls prepare_refund_instruction and submit_refund_execution', () => {
    expect(execService).toContain('prepare_refund_instruction');
    expect(execService).toContain('submit_refund_execution');
    expect(execService).not.toMatch(/payment-providers|provider-interface|processRefund|sandbox/i);
  });

  it('never reports funds moved from prepare/submit', () => {
    expect(execService).toContain('fundsMoved: false');
  });
});

describe('I-7.4.2 — application routes', () => {
  it('prepare route requires refund_prepare RBAC', () => {
    expect(prepareRoute).toContain("assertApiAuthorization(request, 'refund_prepare', 'refund_prepare')");
  });

  it('webhook route uses HMAC + durable processing + confirm_refund_via_webhook', () => {
    expect(webhookRoute).toContain('confirm_refund_via_webhook');
    expect(webhookRoute).toContain('verifyWebhookRequest');
    expect(webhookRoute).toContain('ingestProviderWebhookEvent');
    expect(webhookRoute).toContain('claimProviderWebhookEvent');
    expect(webhookRoute).toContain('completeProviderWebhookEvent');
    expect(webhookRoute).toContain("eventType: 'refundExternallyConfirmed'");
    expect(webhookRoute).toContain('accountingStatus');
    expect(webhookRoute).toContain('accountingRecognized');
    expect(webhookRoute).not.toMatch(/processRefund|sandbox/i);
  });
});

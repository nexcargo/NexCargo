// I-7.3.2 — Financial state-transition authority hardening tests
// Covers: the removed direct authenticated EXECUTE grant on advance_escrow_state,
// the in-function transition-authority matrix, preservation of the original state
// machine/concurrency behaviour, and non-redefinition of protected I-6/I-7
// functions. Live database behaviour is verified separately against the development
// project in rolled-back transactions.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';

const migration = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/087_i732_escrow_transition_authority.sql'),
  'utf8',
);

const escrowService = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/services/escrow-service.ts'),
  'utf8',
);

const FALLBACK_086_SQL = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/086_i731_dispute_authority.sql'),
  'utf8',
);

const PROTECTED_FUNCTIONS = [
  'execute_settlement',
  'approve_settlement',
  'create_settlement_request',
  'confirm_payment_via_webhook',
  'initiate_payment_intent',
  'accept_and_finalize_contract',
  'complete_contract',
  'get_escrow_with_details',
  'update_platform_fee_config',
  'resolve_dispute_financial_outcome',
  'raise_dispute_hold',
];

describe('I-7.3.2 — direct execution boundary', () => {
  it('revokes EXECUTE on advance_escrow_state from every API role', () => {
    for (const role of ['PUBLIC', 'anon', 'authenticated', 'service_role']) {
      expect(migration).toContain(
        `REVOKE ALL ON FUNCTION public.advance_escrow_state(UUID, VARCHAR, UUID) FROM ${role};`,
      );
    }
  });

  it('does not grant advance_escrow_state to any API role', () => {
    expect(migration).not.toMatch(
      /GRANT\s+EXECUTE\s+ON\s+FUNCTION\s+public\.advance_escrow_state/i,
    );
  });

  it('keeps the function SECURITY DEFINER with a pinned search_path', () => {
    expect(migration).toContain('CREATE OR REPLACE FUNCTION public.advance_escrow_state');
    expect(migration).toContain('SECURITY DEFINER');
    expect(migration).toContain("SET search_path TO 'pg_catalog', 'public'");
  });
});

describe('I-7.3.2 — transition authority matrix', () => {
  it('denies MODERATOR and DISPATCHER every transition', () => {
    expect(migration).toContain("v_role IN ('MODERATOR', 'DISPATCHER')");
    expect(migration).toContain(
      'ACCESS_DENIED: role % may not advance a financial escrow state',
    );
  });

  it('reserves DISPUTE_HOLD exits to ADMIN/SUPER_ADMIN', () => {
    expect(migration).toContain("v_row.state = 'DISPUTE_HOLD'");
    expect(migration).toContain(
      'only ADMIN or SUPER_ADMIN may move an escrow out of DISPUTE_HOLD',
    );
  });

  it('reserves payment confirmation to the trusted provider webhook', () => {
    expect(migration).toContain("p_target_state IN ('FUNDS_CONFIRMED', 'FUNDS_LOCKED')");
    expect(migration).toContain(
      'payment confirmation is reserved to the trusted provider webhook',
    );
  });

  it('reserves escrow closure to ADMIN/SUPER_ADMIN', () => {
    expect(migration).toContain("p_target_state = 'ESCROW_CLOSED'");
    expect(migration).toContain('only ADMIN or SUPER_ADMIN may close an escrow');
  });

  it('requires participant ownership or creator/privileged authority', () => {
    expect(migration).toContain('v_is_participant := COALESCE(');
    expect(migration).toContain('v_caller = v_booking.shipper_id OR v_caller = v_booking.transporter_id');
    expect(migration).toContain('v_is_creator := COALESCE(v_row.created_by = v_caller, FALSE)');
    expect(migration).toContain('caller is not a participant or privileged actor for escrow');
  });
});

describe('I-7.3.2 — preserved state machine and concurrency', () => {
  it('retains the complete legal transition table', () => {
    for (const state of [
      'PENDING_CREATION',
      'FUNDS_INITIATED',
      'FUNDS_CONFIRMED',
      'FUNDS_LOCKED',
      'RELEASE_ELIGIBLE',
      'RELEASED',
      'PARTIAL_RELEASE',
      'DISPUTE_HOLD',
      'ESCROW_CLOSED',
    ]) {
      expect(migration).toContain(`'${state}'`);
    }
    expect(migration).toContain('INVALID_TRANSITION: cannot go from % to %');
    expect(migration).toContain('FINAL_STATE_REACHED');
  });

  it('retains the row lock, optimistic version check and idempotency guard', () => {
    expect(migration).toContain('FOR UPDATE');
    expect(migration).toContain('version IS NOT DISTINCT FROM v_row.version');
    expect(migration).toContain('VERSION_CONFLICT: escrow version mismatch, retry required');
    expect(migration).toContain("'action', 'escrow_state_already'");
  });

  it('applies the authority gate before the idempotent replay success', () => {
    const authorityIndex = migration.indexOf('caller is not a participant or privileged actor');
    const idempotencyIndex = migration.indexOf("'action', 'escrow_state_already'");
    expect(authorityIndex).toBeGreaterThan(-1);
    expect(idempotencyIndex).toBeGreaterThan(authorityIndex);
  });

  it('keeps the financial audit trigger asserted', () => {
    expect(migration).toContain('trg_escrow_records_financial_audit');
  });
});

describe('I-7.3.2 — protected I-6/I-7 functions are not redefined', () => {
  for (const fn of PROTECTED_FUNCTIONS) {
    it(`does not redefine ${fn}`, () => {
      expect(migration).not.toMatch(
        new RegExp(`CREATE\\s+(OR\\s+REPLACE\\s+)?FUNCTION\\s+public\\.${fn}\\b`, 'i'),
      );
    });
  }

  it('asserts byte-identical definition and ACL hashes for protected functions', () => {
    expect(migration).toContain('protected function % definition changed');
    expect(migration).toContain('protected function % ACL changed');
    expect(migration).toContain('c07a74dc4d2beef2049254d12f534629'); // execute_settlement
    expect(migration).toContain('a46b817f5b77e6afa99e64ad31a086f5'); // initiate_payment_intent
    expect(migration).toContain('a0c707f6a7dadb96bf675837bf5025fe'); // confirm_payment_via_webhook
  });
});

describe('I-7.3.2 — migration ordering and preserved I-7.3.1 authority', () => {
  it('is a forward-only migration after 086', () => {
    expect(migration).toContain('Migration 087');
    expect(FALLBACK_086_SQL).toContain('Migration 086');
  });

  it('leaves the dispute financial decision boundary from 086 in place', () => {
    expect(FALLBACK_086_SQL).toContain('resolve_dispute_financial_outcome');
    expect(FALLBACK_086_SQL).toContain("v_role NOT IN ('ADMIN', 'SUPER_ADMIN')");
  });
});

describe('I-7.3.2 — application call sites', () => {
  it('does not call the internal transition primitive from a service-role client', () => {
    const advanceBlock = escrowService.slice(
      escrowService.indexOf('async advanceState'),
      escrowService.indexOf('async getEscrowWithDetails'),
    );
    expect(advanceBlock).toContain("supabase.rpc('advance_escrow_state'");
    expect(advanceBlock).not.toContain('createAdminClient');
  });
});

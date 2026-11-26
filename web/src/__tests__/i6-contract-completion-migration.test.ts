// NexCargo I-6.1 — migration 076 regression guard for the three QA defects
// corrected in this increment: F-01, F-02, F-03.
//
// This is STATIC INSPECTION of the migration artifact read from disk (the same
// convention as ws01-pod-completion-invariant.test.ts Part A). It is NOT live
// database verification: the live catalog re-measure and rolled-back RPC probes
// remain environment-bound and are recorded separately in the evidence.
//
//   F-01 — execute_settlement() must declare v_authoritative_amount at function
//          scope; it is referenced after the block that formerly declared it.
//   F-02 — complete_contract() must return the already-COMPLETED result *before*
//          the ACTIVE precondition, so replays and concurrent duplicates succeed.
//   F-03 — completed_at must be nullable, have no default, and only be written by
//          the completion transition (never at migration/creation time).
import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const MIGRATION = readFileSync(
  resolve(process.cwd(), 'src/infrastructure/migrations/076_contract_completion.sql'),
  'utf8',
);

const FUNCTION_END = '$function$;';

function functionBody(startMarker: string): string {
  const start = MIGRATION.indexOf(startMarker);
  if (start === -1) throw new Error(`missing function: ${startMarker}`);
  const end = MIGRATION.indexOf(FUNCTION_END, start);
  return MIGRATION.slice(start, end + FUNCTION_END.length);
}

function section(startMarker: string, endMarker: string): string {
  const start = MIGRATION.indexOf(startMarker);
  const end = MIGRATION.indexOf(endMarker, start);
  if (start === -1 || end === -1) throw new Error(`missing section: ${startMarker}`);
  return MIGRATION.slice(start, end);
}

// Comments intentionally describe the defects; assertions must only see executable SQL.
function stripComments(sql: string): string {
  return sql
    .split('\n')
    .filter((line) => !line.trim().startsWith('--'))
    .join('\n');
}

const completeContract = functionBody('CREATE OR REPLACE FUNCTION public.complete_contract');
const executeSettlement = functionBody('CREATE OR REPLACE FUNCTION public.execute_settlement');
const section1 = stripComments(section('-- SECTION 1', '-- SECTION 2'));

describe('I-6.1 migration 076 — F-03 completed_at semantics', () => {
  it('adds completed_at as a nullable column with no default', () => {
    expect(section1).toContain('ADD COLUMN IF NOT EXISTS completed_at TIMESTAMPTZ;');
    expect(section1).not.toMatch(/ADD COLUMN[^;]*completed_at[^;]*NOT NULL/i);
    expect(section1).not.toMatch(/DEFAULT\s+now\(\)/i);
  });

  it('repairs an earlier defaulted definition if re-run', () => {
    expect(section1).toContain('ALTER COLUMN completed_at DROP DEFAULT;');
    expect(section1).toContain('ALTER COLUMN completed_at DROP NOT NULL;');
  });

  it('clears timestamps that do not represent an actual completion', () => {
    expect(section1).toMatch(
      /UPDATE logistics_schema\.contracts\s+SET completed_at = NULL\s+WHERE acceptance_status <> 'COMPLETED'/,
    );
  });

  it('indexes only rows that actually carry a completion timestamp', () => {
    expect(section1).toMatch(/CREATE INDEX IF NOT EXISTS idx_contracts_completed_at/);
    expect(section1).toMatch(/WHERE completed_at IS NOT NULL/);
  });

  it('only writes contracts.completed_at in the completion transition', () => {
    const contractFn = stripComments(functionBody('CREATE OR REPLACE FUNCTION public.complete_contract'));
    const writes = contractFn.match(/completed_at\s*=\s*now\(\)/g) ?? [];
    expect(writes).toHaveLength(1);
  });
});

describe('I-6.1 migration 076 — F-02 complete_contract idempotency', () => {
  const sql = stripComments(completeContract);

  it('returns the already-COMPLETED result before the ACTIVE precondition', () => {
    const idempotencyGuard = sql.indexOf("IF v_contract_row.acceptance_status = 'COMPLETED' THEN");
    const activeCheck = sql.indexOf("IF v_contract_row.acceptance_status <> 'ACTIVE' THEN");

    expect(idempotencyGuard).toBeGreaterThan(-1);
    expect(activeCheck).toBeGreaterThan(idempotencyGuard);
    expect(sql.slice(idempotencyGuard, activeCheck)).toContain("'contract_already_completed'");
  });

  it('locks the contract row before reading it (concurrent callers serialize)', () => {
    const lock = sql.indexOf('FOR UPDATE');
    const guard = sql.indexOf("acceptance_status = 'COMPLETED'");
    expect(lock).toBeGreaterThan(-1);
    expect(guard).toBeGreaterThan(lock);
  });

  it('does not mutate state on the idempotent path and has a single completion UPDATE', () => {
    expect(sql.match(/SET acceptance_status = 'COMPLETED'/g) ?? []).toHaveLength(1);
    const idempotencyGuard = sql.indexOf("IF v_contract_row.acceptance_status = 'COMPLETED' THEN");
    const activeCheck = sql.indexOf("IF v_contract_row.acceptance_status <> 'ACTIVE' THEN");
    const idempotentBranch = sql.slice(idempotencyGuard, activeCheck);
    expect(idempotentBranch).not.toMatch(/UPDATE logistics_schema\.contracts/);
    expect(idempotentBranch).not.toContain('completed_at = now()');
  });
});

describe('I-6.1 migration 076 — F-01 execute_settlement variable scope', () => {
  const sql = stripComments(executeSettlement);

  it('declares v_authoritative_amount once, in the function-level DECLARE block', () => {
    const declarations = sql.match(/v_authoritative_amount\s+DECIMAL\(12,2\);/g) ?? [];
    expect(declarations).toHaveLength(1);

    const declarationAt = sql.indexOf('v_authoritative_amount DECIMAL(12,2);');
    const beginAt = sql.indexOf('BEGIN');
    const firstAssignment = sql.indexOf('v_authoritative_amount :=');

    expect(declarationAt).toBeGreaterThan(-1);
    expect(declarationAt).toBeLessThan(beginAt);
    expect(firstAssignment).toBeGreaterThan(beginAt);
  });

  it('does not re-declare v_authoritative_amount in a nested block', () => {
    expect(sql).not.toMatch(/DECLARE\s+v_authoritative_amount/);
  });

  it('uses v_authoritative_amount after the former nested block and in the final payload', () => {
    const beginAt = sql.indexOf('BEGIN');
    const feeCalculation = sql.indexOf('v_platform_fee := ROUND(v_authoritative_amount');
    const finalPayload = sql.lastIndexOf("'authoritative_amount', v_authoritative_amount");
    expect(feeCalculation).toBeGreaterThan(beginAt);
    expect(finalPayload).toBeGreaterThan(feeCalculation);
  });
});

describe('I-6.1 migration 076 — D-I6-02 settlement contract gate', () => {
  const sql = stripComments(executeSettlement);

  it('rejects settlement unless the associated contract is COMPLETED', () => {
    expect(sql).toContain("IF v_contract.acceptance_status <> 'COMPLETED' THEN");
    expect(sql).toContain('CONTRACT_NOT_COMPLETED');
  });

  it('enforces the gate before any ledger mutation', () => {
    const gate = sql.indexOf("IF v_contract.acceptance_status <> 'COMPLETED' THEN");
    const ledgerInsert = sql.indexOf('INSERT INTO financial_schema.financial_ledger_entries');
    expect(gate).toBeGreaterThan(-1);
    expect(ledgerInsert).toBeGreaterThan(gate);
  });

  it('stays SECURITY DEFINER with a pinned search_path', () => {
    expect(sql).toContain('SECURITY DEFINER');
    expect(sql).toContain("SET search_path TO 'pg_catalog','public'");
  });

  it('authorizes the settlement caller and coalesces the predicate to FALSE', () => {
    expect(sql).toContain("v_caller = v_shipper_id");
    expect(sql).toContain("'ACCESS_DENIED: caller is not authorized to execute settlement");
    const authBlock = sql.slice(sql.indexOf('v_role :='), sql.indexOf('ESCROW_NOT_RELEASABLE'));
    expect(authBlock).toMatch(/IF NOT COALESCE\(/);
  });

  it('reserves financial execution for the shipper and Admin/Super Admin, never Moderator', () => {
    // PROMPT 0 v1.3 and MOD-005 Sec.5.5: a Moderator investigates and recommends
    // but may not exercise financial authority. Completion authority (Section 2)
    // is operational and separate from this financial boundary.
    expect(sql).toContain("OR v_role IN ('ADMIN', 'SUPER_ADMIN')");
    expect(sql).not.toContain("'ADMIN', 'SUPER_ADMIN', 'MODERATOR'");
    expect(sql).not.toContain("'MODERATOR'");
  });
});

describe('I-6.1 migration 076 — F-07 party authorization and signature evidence', () => {
  const sql = stripComments(completeContract);

  it('derives authorization from the booking parties, never auth.uid() alone', () => {
    expect(sql).toContain('v_caller = v_booking_row.shipper_id');
    expect(sql).toContain('v_caller = v_booking_row.transporter_id');
    expect(sql).toContain("v_role IN ('ADMIN', 'SUPER_ADMIN', 'MODERATOR')");
    // The NULL-role predicate must not be able to nullify the guard.
    expect(sql).toMatch(/v_authorized := COALESCE\(/);
  });

  it('requires both persisted party acceptances and the derived signature evidence', () => {
    expect(sql).toContain('v_contract_row.shipper_accepted_at IS NULL');
    expect(sql).toContain('v_contract_row.transporter_accepted_at IS NULL');
    expect(sql).toContain('CONTRACT_SIGNATURES_INCOMPLETE');
    expect(sql).toContain('v_contract_row.num_signatories < 2');
    expect(sql).toContain("v_contract_row.digital_signature_status <> 'EXECUTED'");
  });
});

describe('I-6.1 migration 076 — F-09 exact relationship resolution', () => {
  const sql = stripComments(completeContract);

  it('never selects the tracking record or POD with LIMIT 1', () => {
    expect(sql).not.toMatch(/shipment_tracking_records[\s\S]*?LIMIT 1/i);
    expect(sql).not.toMatch(/proof_of_delivery[\s\S]*?LIMIT 1/i);
  });

  it('rejects zero or multiple tracking candidates for the contract/booking', () => {
    expect(sql).toContain('CONTRACT_NO_TRACKING_RECORD');
    expect(sql).toContain('CONTRACT_AMBIGUOUS_TRACKING');
    expect(sql).toContain('contract_id = p_contract_id OR contract_id IS NULL');
  });

  it('requires exactly one VERIFIED POD bound to both tracking and booking', () => {
    expect(sql).toContain('CONTRACT_POD_NOT_VERIFIED');
    expect(sql).toContain('CONTRACT_AMBIGUOUS_POD');
    expect(sql).toContain('tracking_id = v_tracking_row.id');
    expect(sql).toContain('booking_id = v_booking_row.id');
    expect(sql).toContain("verification_status = 'VERIFIED'");
  });
});

describe('I-6.1 migration 076 — atomic contract + tracking completion', () => {
  const sql = stripComments(functionBody('CREATE OR REPLACE FUNCTION public.complete_contract_with_tracking'));

  it('composes the existing complete_contract() instead of duplicating contract rules', () => {
    expect(sql).toContain('v_result := public.complete_contract(p_contract_id, p_correlation_id);');
  });

  it('requires tracking authority distinct from contract-completion authority', () => {
    expect(sql).toContain("v_role IN ('ADMIN', 'SUPER_ADMIN', 'MODERATOR', 'DISPATCHER')");
    expect(sql).toContain('v_caller = v_booking_row.transporter_id');
    expect(sql).toContain("has_operational_scope('tracking_update')");
    expect(sql).toContain('ACCESS_DENIED: caller is not authorized to complete tracking');
    expect(sql).toMatch(/IF NOT COALESCE\(/);
  });

  it('advances the locked tracking row and records the transition event', () => {
    expect(sql).toContain('FOR UPDATE;');
    expect(sql).toContain("SET status = 'COMPLETED'");
    expect(sql).toContain("'SHIPMENT_COMPLETED'");
    expect(sql).toContain("'tracking_completed', v_tracking_completed");
  });

  it('fails closed on ambiguous or non-DELIVERED tracking', () => {
    expect(sql).toContain('CONTRACT_AMBIGUOUS_TRACKING');
    expect(sql).toContain('CONTRACT_NO_TRACKING_RECORD');
    expect(sql).toContain('CONTRACT_SHIPMENT_NOT_DELIVERED');
  });

  it('is idempotent for an already-COMPLETED tracking record', () => {
    expect(sql).toContain("IF v_tracking_row.status = 'COMPLETED' THEN");
    expect(sql).toContain("'tracking_completed', FALSE");
  });

  it('grants execution only to authenticated', () => {
    const allSql = stripComments(MIGRATION);
    expect(allSql).toContain('REVOKE EXECUTE ON FUNCTION public.complete_contract_with_tracking(UUID, UUID) FROM service_role;');
    expect(allSql).toContain('GRANT EXECUTE ON FUNCTION public.complete_contract_with_tracking(UUID, UUID) TO authenticated;');
  });
});

describe('I-6.1 migration 077 — ledger reference width correction', () => {
  const m077 = readFileSync(
    resolve(process.cwd(), 'src/infrastructure/migrations/077_i61_ledger_reference_width.sql'),
    'utf8',
  );

  it('widens source and destination beyond the 50-character 007 definition', () => {
    expect(m077).toMatch(/ALTER COLUMN source TYPE VARCHAR\(100\)/);
    expect(m077).toMatch(/ALTER COLUMN destination TYPE VARCHAR\(100\)/);
  });

  it('asserts the width can hold TRANSPORTER_PAYABLE_<uuid> (58 chars)', () => {
    expect(m077).toContain('v_src < 58');
    expect(m077).toContain('v_dst < 58');
  });

  it('also carries the same correction in 076 for clean environments', () => {
    const allSql = stripComments(MIGRATION);
    expect(allSql).toMatch(/ALTER TABLE financial_schema\.financial_ledger_entries\s+ALTER COLUMN source TYPE VARCHAR\(100\)/);
    expect(allSql).toMatch(/ALTER COLUMN destination TYPE VARCHAR\(100\)/);
  });
});

describe('I-6.1 migration 078 — financial role boundary correction', () => {
  const m078 = readFileSync(
    resolve(process.cwd(), 'src/infrastructure/migrations/078_i61_financial_role_boundary.sql'),
    'utf8',
  );
  const m078Sql = stripComments(m078);

  it('replaces the settlement function with the same pinned SECDEF contract', () => {
    expect(m078Sql).toContain('CREATE OR REPLACE FUNCTION public.execute_settlement(');
    expect(m078Sql).toContain('SECURITY DEFINER');
    expect(m078Sql).toContain("SET search_path TO 'pg_catalog','public'");
  });

  it('excludes Moderator from the financial allowlist', () => {
    expect(m078Sql).toContain("OR v_role IN ('ADMIN', 'SUPER_ADMIN')");
    expect(m078Sql).not.toContain("OR v_role IN ('ADMIN', 'SUPER_ADMIN', 'MODERATOR')");
  });

  it('preserves the D-I6-02 contract gate and grant containment', () => {
    expect(m078Sql).toContain('CONTRACT_NOT_COMPLETED');
    expect(m078Sql).toContain('REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM anon;');
    expect(m078Sql).toContain('REVOKE EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) FROM service_role;');
    expect(m078Sql).toContain('GRANT EXECUTE ON FUNCTION public.execute_settlement(UUID, UUID) TO authenticated;');
  });
});

describe('I-6.1 migration 076 — F-12 lifecycle correctness and dependency restoration', () => {
  const settlementSql = stripComments(executeSettlement);
  const allSql = stripComments(MIGRATION);

  it('preserves the original correlation_id when none is supplied', () => {
    expect(settlementSql).not.toContain('correlation_id = p_correlation_id');
    expect(allSql).toContain('correlation_id = COALESCE(p_correlation_id, v_contract_row.correlation_id)');
    expect(allSql).toContain('correlation_id = COALESCE(p_correlation_id, correlation_id)');
  });

  it('routes FUNDS_LOCKED through RELEASE_ELIGIBLE and never jumps straight to RELEASED', () => {
    const lockedBranch = settlementSql.slice(
      settlementSql.indexOf("IF v_escrow.state = 'FUNDS_LOCKED'"),
      settlementSql.indexOf('v_target_state := CASE'),
    );
    expect(lockedBranch).toContain("'RELEASE_ELIGIBLE'");
    expect(lockedBranch).not.toContain("'RELEASED'");
    expect(settlementSql).toContain("WHEN v_settlement.settlement_type IN ('MILESTONE', 'REFUND') THEN 'PARTIAL_RELEASE'");
  });

  it('evaluates same-state idempotency before transition validation', () => {
    const idempotent = allSql.indexOf('IF v_row.state = p_target_state THEN');
    const transition = allSql.indexOf('CASE v_row.state');
    expect(idempotent).toBeGreaterThan(-1);
    expect(transition).toBeGreaterThan(idempotent);
  });

  it('restores platform_fee_config with a system seed that does not need a real auth user', () => {
    expect(allSql).toContain('CREATE TABLE IF NOT EXISTS financial_schema.platform_fee_config');
    expect(allSql).toContain("SELECT 'default_platform_fee', 5.00, 'MZN', now(), NULL");
    expect(allSql).toContain('ALTER COLUMN created_by DROP NOT NULL');
  });

  it('widens the ledger sequence CHECK to the 4-entry settlement ledger', () => {
    expect(allSql).toContain('DROP CONSTRAINT IF EXISTS financial_ledger_entries_entry_sequence_check');
    expect(allSql).toMatch(/CHECK \(entry_sequence BETWEEN 1 AND 4\)/);
  });
});

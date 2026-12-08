// NexCargo I-7 WS3 — provider readiness classification tests
//
// Truthfulness invariants: sandbox availability is never reported as a live,
// verified or production-ready channel.

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { getProviderReadiness } from '@/infrastructure/payment-providers/provider-config';

const REQUIRED_CHANNELS = ['M-Pesa', 'e-Mola', 'mKesh', 'Bank transfer', 'Visa', 'Mastercard'];

describe('I-7 WS3 — provider readiness', () => {
  it('classifies every provider as sandbox-only without credentials', () => {
    const readiness = getProviderReadiness({});
    expect(readiness).toHaveLength(6);
    for (const entry of readiness) {
      expect(entry.classification).toBe('SANDBOX_ONLY');
      expect(entry.sandboxAvailable).toBe(true);
      expect(entry.productionReady).toBe(false);
      expect(entry.liveExecutionAuthorized).toBe(false);
    }
  });

  it('covers all six required channels exactly once', () => {
    const channels = getProviderReadiness({}).flatMap((entry) => entry.channels);
    for (const channel of REQUIRED_CHANNELS) {
      expect(channels.filter((value) => value === channel)).toHaveLength(1);
    }
  });

  it('never reports production-ready while live execution is unauthorized', () => {
    const readiness = getProviderReadiness({
      MPESA_API_KEY: 'key',
      MPESA_API_SECRET: 'secret',
      MPESA_PASSKEY: 'passkey',
      PROVIDER_MPESA_VERIFIED: 'true',
    });
    const mpesa = readiness.find((entry) => entry.id === 'MPESA');
    expect(mpesa?.credentialsPresent).toBe(true);
    expect(mpesa?.integrationVerified).toBe(true);
    expect(mpesa?.classification).toBe('VERIFIED_INTEGRATION');
    expect(mpesa?.productionReady).toBe(false);
  });

  it('does not treat a missing credential set as configured', () => {
    const mpesa = getProviderReadiness({ MPESA_API_KEY: 'key' }).find((entry) => entry.id === 'MPESA');
    expect(mpesa?.credentialsPresent).toBe(false);
    expect(mpesa?.credentialsMissing).toEqual(['MPESA_API_SECRET', 'MPESA_PASSKEY']);
  });

  it('readiness route is governance-only and states sandbox is not live', () => {
    const route = readFileSync(
      resolve(process.cwd(), 'src/app/api/providers/readiness/route.ts'),
      'utf8',
    );
    expect(route).toContain("assertApiAuthorization(request, 'provider_readiness', 'provider_readiness_read')");
    expect(route).toContain('Sandbox availability does not imply a live provider integration');
  });
});

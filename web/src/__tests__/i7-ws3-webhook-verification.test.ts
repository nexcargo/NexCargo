// NexCargo I-7 WS3 — shared webhook verification tests
//
// Covers provider-scoped secret resolution, HMAC validation, timestamp parsing
// and stale/future rejection. No provider signature scheme is invented here.

import { webcrypto } from 'node:crypto';
import { createHmac } from 'node:crypto';
import { beforeAll, describe, expect, it, vi } from 'vitest';
import {
  normaliseWebhookProvider,
  parseWebhookTimestamp,
  resolveWebhookSecret,
  verifyWebhookRequest,
} from '@/infrastructure/payments/webhook-verification';

beforeAll(() => {
  vi.stubGlobal('crypto', webcrypto);
});

const sign = (body: string, secret: string) =>
  createHmac('sha256', secret).update(body).digest('hex');

describe('I-7 WS3 — webhook secret resolution', () => {
  it('prefers a provider-scoped secret over the global secret', () => {
    const result = resolveWebhookSecret('MPESA', {
      WEBHOOK_SECRET_MPESA: 'provider-secret',
      WEBHOOK_SECRET: 'global-secret',
    });
    expect(result).toEqual({ secret: 'provider-secret', source: 'provider' });
  });

  it('falls back to the global secret', () => {
    expect(resolveWebhookSecret('MPESA', { WEBHOOK_SECRET: 'global-secret' })).toEqual({
      secret: 'global-secret',
      source: 'global',
    });
  });

  it('fails closed when nothing is configured', () => {
    expect(resolveWebhookSecret('MPESA', {})).toEqual({ secret: undefined, source: 'none' });
  });
});

describe('I-7 WS3 — provider normalisation', () => {
  it('maps known aliases and rejects unknown values', () => {
    expect(normaliseWebhookProvider('M-Pesa')).toBe('MPESA');
    expect(normaliseWebhookProvider('e_mola')).toBe('EMOLA');
    expect(normaliseWebhookProvider('MASTERCARD')).toBe('CARD');
    expect(normaliseWebhookProvider('not-a-provider')).toBeNull();
  });
});

describe('I-7 WS3 — timestamp parsing', () => {
  it('accepts epoch milliseconds, epoch seconds and ISO strings', () => {
    expect(parseWebhookTimestamp(1_700_000_000_000)).toBe(1_700_000_000_000);
    expect(parseWebhookTimestamp(1_700_000_000)).toBe(1_700_000_000_000);
    expect(parseWebhookTimestamp('2026-12-08T00:00:00.000Z')).toBe(Date.parse('2026-12-08T00:00:00.000Z'));
    expect(parseWebhookTimestamp('not-a-date')).toBeNull();
  });
});

describe('I-7 WS3 — verifyWebhookRequest', () => {
  const body = JSON.stringify({ provider: 'MPESA', event: 'payment.confirmed' });

  it('accepts a correctly signed fresh callback', async () => {
    const timestamp = String(Date.now());
    const headers = new Headers({
      'x-webhook-signature': sign(body, 'provider-secret'),
      'x-webhook-timestamp': timestamp,
    });
    const result = await verifyWebhookRequest({
      rawBody: body,
      headers,
      payload: { provider: 'MPESA' },
      requireHeaderTimestamp: true,
      env: { WEBHOOK_SECRET_MPESA: 'provider-secret', WEBHOOK_SECRET: 'global-secret' },
    });
    expect(result).toMatchObject({ ok: true, provider: 'MPESA', secretSource: 'provider' });
  });

  it('rejects an invalid signature', async () => {
    const result = await verifyWebhookRequest({
      rawBody: body,
      headers: { 'x-webhook-signature': 'deadbeef', 'x-webhook-timestamp': String(Date.now()) },
      payload: { provider: 'MPESA' },
      requireHeaderTimestamp: true,
      env: { WEBHOOK_SECRET: 'global-secret' },
    });
    expect(result).toMatchObject({ ok: false, reason: 'invalid_signature' });
  });

  it('rejects a stale timestamp', async () => {
    const timestamp = String(Date.now() - 10 * 60 * 1000);
    const result = await verifyWebhookRequest({
      rawBody: body,
      headers: {
        'x-webhook-signature': sign(body, 'global-secret'),
        'x-webhook-timestamp': timestamp,
      },
      payload: { provider: 'MPESA' },
      requireHeaderTimestamp: true,
      env: { WEBHOOK_SECRET: 'global-secret' },
    });
    expect(result).toMatchObject({ ok: false, reason: 'stale_timestamp' });
  });

  it('rejects a missing timestamp when one is mandatory', async () => {
    const result = await verifyWebhookRequest({
      rawBody: body,
      headers: { 'x-webhook-signature': sign(body, 'global-secret') },
      payload: { provider: 'MPESA' },
      requireHeaderTimestamp: true,
      env: { WEBHOOK_SECRET: 'global-secret' },
    });
    expect(result).toMatchObject({ ok: false, reason: 'missing_timestamp' });
  });

  it('rejects when no secret is configured', async () => {
    const result = await verifyWebhookRequest({
      rawBody: body,
      headers: { 'x-webhook-signature': sign(body, 'anything') },
      payload: { provider: 'MPESA' },
      env: {},
    });
    expect(result).toMatchObject({ ok: false, reason: 'missing_webhook_secret' });
  });
});

// NexCargo I-7 WS3 - shared webhook verification
//
// Authority: ESS-001D (mandatory signature/timestamp/source validation, fail closed).
//
// This is deliberately small: one HMAC scheme, optional per-provider secrets, and
// a bounded timestamp window. It does NOT invent provider-specific signature
// algorithms. Those remain blocked until verified provider documentation exists.
// A channel-specific secret is used only when WEBHOOK_SECRET_<PROVIDER> is set;
// otherwise the existing global WEBHOOK_SECRET remains the fallback.

export interface WebhookVerificationInput {
  rawBody: string;
  headers: Headers | Record<string, string | undefined>;
  payload?: Record<string, unknown>;
  provider?: string | null;
  /** When true, x-webhook-timestamp is mandatory (refund/settlement behaviour). */
  requireHeaderTimestamp?: boolean;
  /** Explicit timestamp value to validate when no header is required. */
  timestamp?: unknown;
  maxSkewMs?: number;
  maxAgeMs?: number;
  env?: Record<string, string | undefined>;
}

export interface WebhookVerificationResult {
  ok: boolean;
  provider: string | null;
  secretSource: 'provider' | 'global' | 'none';
  reason?: string;
}

const DEFAULT_MAX_SKEW_MS = 5 * 60 * 1000;

function headerValue(
  headers: Headers | Record<string, string | undefined>,
  name: string,
): string {
  if (typeof (headers as Headers).get === 'function') {
    return (headers as Headers).get(name) ?? '';
  }
  const record = headers as Record<string, string | undefined>;
  return record[name] ?? record[name.toLowerCase()] ?? '';
}

/** Normalises provider labels without accepting arbitrary secret-variable names. */
export function normaliseWebhookProvider(raw: unknown): string | null {
  if (raw === undefined || raw === null) return null;
  const value = String(raw).trim().toUpperCase().replace(/[^A-Z0-9]+/g, '_');
  if (!value) return null;

  const aliases: Record<string, string> = {
    M_PESA: 'MPESA',
    MPESA: 'MPESA',
    E_MOLA: 'EMOLA',
    EMOLA: 'EMOLA',
    MKESH: 'MKESH',
    M_KESH: 'MKESH',
    CARD: 'CARD',
    VISA: 'CARD',
    MASTERCARD: 'CARD',
    BANK: 'BANK_TRANSFER',
    BANK_TRANSFER: 'BANK_TRANSFER',
    PAYPAL: 'PAYPAL',
  };
  return aliases[value] ?? null;
}

function deriveProvider(input: WebhookVerificationInput): string | null {
  const explicit = normaliseWebhookProvider(input.provider);
  if (explicit) return explicit;

  const fromHeader = normaliseWebhookProvider(headerValue(input.headers, 'x-provider'));
  if (fromHeader) return fromHeader;

  const payload = input.payload ?? {};
  return (
    normaliseWebhookProvider(payload.provider) ??
    normaliseWebhookProvider(payload.providerId) ??
    normaliseWebhookProvider(payload.paymentMethod)
  );
}

export function resolveWebhookSecret(
  provider: string | null,
  env: Record<string, string | undefined> = process.env,
): { secret: string | undefined; source: 'provider' | 'global' | 'none' } {
  if (provider) {
    const providerSecret = env[`WEBHOOK_SECRET_${provider}`];
    if (typeof providerSecret === 'string' && providerSecret.trim() !== '') {
      return { secret: providerSecret, source: 'provider' };
    }
  }
  const globalSecret = env.WEBHOOK_SECRET;
  if (typeof globalSecret === 'string' && globalSecret.trim() !== '') {
    return { secret: globalSecret, source: 'global' };
  }
  return { secret: undefined, source: 'none' };
}

export async function verifyWebhookHmac(
  payload: string,
  expectedSignature: string,
  secret: string,
): Promise<boolean> {
  if (!expectedSignature || !secret) return false;

  try {
    const encoder = new TextEncoder();
    const cryptoKey = await crypto.subtle.importKey(
      'raw',
      encoder.encode(secret),
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['sign'],
    );
    const sigBuffer = await crypto.subtle.sign('HMAC', cryptoKey, encoder.encode(payload));
    const actualSignature = Array.from(new Uint8Array(sigBuffer))
      .map((b) => b.toString(16).padStart(2, '0'))
      .join('');

    // Constant-time comparison.
    if (actualSignature.length !== expectedSignature.length) return false;
    let result = 0;
    for (let i = 0; i < actualSignature.length; i++) {
      result |= actualSignature.charCodeAt(i) ^ expectedSignature.charCodeAt(i);
    }
    return result === 0;
  } catch {
    return false;
  }
}

/**
 * Parses ms/seconds epochs and ISO timestamps. Providers in this repository use
 * epoch milliseconds for refunds/settlements; ISO is accepted for portability.
 */
export function parseWebhookTimestamp(raw: unknown): number | null {
  if (raw === undefined || raw === null || String(raw).trim() === '') return null;
  const text = String(raw).trim();
  const numeric = Number(text);
  if (Number.isFinite(numeric)) {
    // Values below 1e12 are seconds, not milliseconds.
    return numeric < 1_000_000_000_000 ? numeric * 1000 : numeric;
  }
  const parsed = Date.parse(text);
  return Number.isFinite(parsed) ? parsed : null;
}

export async function verifyWebhookRequest(
  input: WebhookVerificationInput,
): Promise<WebhookVerificationResult> {
  const env = input.env ?? process.env;
  const provider = deriveProvider(input);
  const { secret, source } = resolveWebhookSecret(provider, env);

  if (!secret) {
    return { ok: false, provider, secretSource: 'none', reason: 'missing_webhook_secret' };
  }

  const signature = headerValue(input.headers, 'x-webhook-signature');
  if (!signature) {
    return { ok: false, provider, secretSource: source, reason: 'missing_signature' };
  }
  if (!(await verifyWebhookHmac(input.rawBody, signature, secret))) {
    return { ok: false, provider, secretSource: source, reason: 'invalid_signature' };
  }

  const headerTimestamp = headerValue(input.headers, 'x-webhook-timestamp');
  const rawTimestamp = input.requireHeaderTimestamp
    ? headerTimestamp
    : (input.timestamp ?? (headerTimestamp || null));

  if (rawTimestamp === null || rawTimestamp === undefined || String(rawTimestamp).trim() === '') {
    if (input.requireHeaderTimestamp) {
      return { ok: false, provider, secretSource: source, reason: 'missing_timestamp' };
    }
    return { ok: true, provider, secretSource: source };
  }

  const timestamp = parseWebhookTimestamp(rawTimestamp);
  if (timestamp === null) {
    return { ok: false, provider, secretSource: source, reason: 'invalid_timestamp' };
  }

  const now = Date.now();
  const maxSkewMs = input.maxSkewMs ?? DEFAULT_MAX_SKEW_MS;
  const maxAgeMs = input.maxAgeMs ?? maxSkewMs;

  if (timestamp - now > maxSkewMs) {
    return { ok: false, provider, secretSource: source, reason: 'future_timestamp' };
  }
  if (now - timestamp > maxAgeMs) {
    return { ok: false, provider, secretSource: source, reason: 'stale_timestamp' };
  }

  return { ok: true, provider, secretSource: source };
}

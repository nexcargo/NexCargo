// NexCargo — I-7.2.1 server-only payment provider configuration
// Authority: I-7.2.1 provider integration foundation.
//
// SECURITY:
//   * This module reads process.env and MUST only be imported by server-side code
//     (route handlers, services, adapters). Never import it from a client component.
//   * It never references NEXT_PUBLIC_* variables for credentials.
//   * It never returns or logs credential values; only presence is reported.
//   * Live provider execution is hard-disabled in I-7.2.1. Requesting "live"
//     resolves safely to sandbox and emits a warning.
//
// DEPLOYMENT NOTE: environment files in the repository do not configure the
// deployment platform. Each runtime must supply its own environment variables.

export const PROVIDER_IDS = [
  'MPESA',
  'EMOLA',
  'MKESH',
  'CARD',
  'BANK_TRANSFER',
  'PAYPAL',
] as const;

export type ProviderId = (typeof PROVIDER_IDS)[number];
export type ProviderMode = 'sandbox' | 'live';

/** Credential variable names per provider. Values are never exposed. */
const CREDENTIAL_ENV_KEYS: Record<ProviderId, readonly string[]> = {
  // I-7 WS3: align with the names the deployment actually supplies. The previous
  // MPESA_PUBLIC_KEY/SERVICE_PROVIDER_CODE set did not match the configured
  // MPESA_API_KEY/API_SECRET/PASSKEY values, so readiness reported credentials
  // absent even when M-Pesa settings existed. A verified Vodacom contract must
  // still confirm the real credential shape before activation.
  MPESA: ['MPESA_API_KEY', 'MPESA_API_SECRET', 'MPESA_PASSKEY'],
  EMOLA: ['EMOLA_API_KEY', 'EMOLA_API_SECRET'],
  MKESH: ['MKESH_API_KEY', 'MKESH_API_SECRET'],
  CARD: ['CARD_API_KEY', 'CARD_API_SECRET'],
  BANK_TRANSFER: ['BANK_TRANSFER_API_KEY'],
  PAYPAL: ['PAYPAL_CLIENT_ID', 'PAYPAL_CLIENT_SECRET'],
};

/** Explicit integration-verification flags. Default false; never self-asserted. */
const PROVIDER_VERIFIED_ENV_KEYS: Record<ProviderId, string> = {
  MPESA: 'PROVIDER_MPESA_VERIFIED',
  EMOLA: 'PROVIDER_EMOLA_VERIFIED',
  MKESH: 'PROVIDER_MKESH_VERIFIED',
  CARD: 'PROVIDER_CARD_VERIFIED',
  BANK_TRANSFER: 'PROVIDER_BANK_TRANSFER_VERIFIED',
  PAYPAL: 'PROVIDER_PAYPAL_VERIFIED',
};

/** Per-provider mode override variable, falling back to the global mode. */
const PROVIDER_MODE_ENV_KEYS: Record<ProviderId, string> = {
  MPESA: 'MPESA_MODE',
  EMOLA: 'EMOLA_MODE',
  MKESH: 'MKESH_MODE',
  CARD: 'CARD_MODE',
  BANK_TRANSFER: 'BANK_TRANSFER_MODE',
  PAYPAL: 'PAYPAL_MODE',
};

/**
 * I-7.2.1 authorizes the foundation only. Real provider execution must be a
 * separate, explicitly authorized increment. Keep this false.
 */
export const LIVE_PROVIDER_EXECUTION_AUTHORIZED = false;

/** Variables that must never carry a credential through the public bundle. */
const FORBIDDEN_PUBLIC_SECRET_PATTERN =
  /^NEXT_PUBLIC_.*(_API_KEY|_API_SECRET|_SECRET|_PASSKEY|_CLIENT_SECRET|_PRIVATE_KEY|_PUBLIC_KEY)$/i;

export interface ProviderSummary {
  id: ProviderId;
  /** Mode requested by configuration (before the live-execution guard). */
  requestedMode: ProviderMode;
  /** Mode actually in force. Always sandbox in I-7.2.1. */
  mode: ProviderMode;
  credentialsPresent: boolean;
}

export interface ProviderConfig {
  requestedMode: ProviderMode;
  effectiveMode: ProviderMode;
  liveExecutionAuthorized: boolean;
  providers: ProviderSummary[];
  warnings: string[];
}

export interface ProviderCredentials {
  provider: ProviderId;
  apiKey?: string;
  apiSecret?: string;
  publicKey?: string;
  serviceProviderCode?: string;
  passkey?: string;
}

export type ProviderReadinessClassification =
  | 'SANDBOX_ONLY'
  | 'CONFIGURED_UNVERIFIED'
  | 'VERIFIED_INTEGRATION'
  | 'PRODUCTION_READY';

export interface ProviderReadiness {
  id: ProviderId;
  /** Payment channels served by this provider entry. */
  channels: readonly string[];
  requestedMode: ProviderMode;
  effectiveMode: ProviderMode;
  sandboxAvailable: true;
  credentialsPresent: boolean;
  credentialsMissing: readonly string[];
  integrationVerified: boolean;
  liveExecutionAuthorized: boolean;
  productionReady: boolean;
  classification: ProviderReadinessClassification;
  reasons: readonly string[];
}

type Env = Record<string, string | undefined>;

function hasValue(env: Env, key: string): boolean {
  const value = env[key];
  return typeof value === 'string' && value.trim() !== '';
}

function normalizeMode(raw: string | undefined): ProviderMode | null {
  if (raw === undefined) return null;
  const value = raw.trim().toLowerCase();
  if (value === '' || value === 'sandbox' || value === 'test' || value === 'disabled') {
    return 'sandbox';
  }
  if (value === 'live' || value === 'production' || value === 'prod') return 'live';
  return null;
}

function assertNoPublicSecrets(env: Env): void {
  for (const key of Object.keys(env)) {
    if (FORBIDDEN_PUBLIC_SECRET_PATTERN.test(key) && hasValue(env, key)) {
      throw new Error(
        `Provider credential must not use a NEXT_PUBLIC_ variable (found ${key}). ` +
          'Move it to a server-only environment variable.',
      );
    }
  }
}

/**
 * Builds the effective provider configuration for the current runtime.
 * Pure with respect to the supplied env map, so it is safe to unit test.
 */
export function loadProviderConfig(env: Env = process.env): ProviderConfig {
  assertNoPublicSecrets(env);

  const warnings: string[] = [];
  const globalRaw = env.PAYMENT_PROVIDER_MODE;
  const globalMode = normalizeMode(globalRaw);

  if (globalRaw !== undefined && globalMode === null) {
    warnings.push(
      `Unrecognised PAYMENT_PROVIDER_MODE value "${globalRaw}"; defaulting to sandbox.`,
    );
  }

  const requestedMode: ProviderMode = globalMode ?? 'sandbox';
  const liveExecutionAuthorized = LIVE_PROVIDER_EXECUTION_AUTHORIZED;

  if (requestedMode === 'live' && !liveExecutionAuthorized) {
    warnings.push(
      'Live provider execution is not authorized in I-7.2.1; sandbox mode is in force.',
    );
  }

  const effectiveMode: ProviderMode =
    requestedMode === 'live' && liveExecutionAuthorized ? 'live' : 'sandbox';

  const providers: ProviderSummary[] = PROVIDER_IDS.map((id) => {
    const overrideRaw = env[PROVIDER_MODE_ENV_KEYS[id]];
    const overrideMode = normalizeMode(overrideRaw);
    if (overrideRaw !== undefined && overrideMode === null) {
      warnings.push(
        `Unrecognised ${PROVIDER_MODE_ENV_KEYS[id]} value "${overrideRaw}"; using ${requestedMode}.`,
      );
    }
    const providerRequested = overrideMode ?? requestedMode;
    return {
      id,
      requestedMode: providerRequested,
      mode:
        providerRequested === 'live' && liveExecutionAuthorized ? 'live' : 'sandbox',
      credentialsPresent: CREDENTIAL_ENV_KEYS[id].every((key) => hasValue(env, key)),
    };
  });

  return {
    requestedMode,
    effectiveMode,
    liveExecutionAuthorized,
    providers,
    warnings,
  };
}

/** Runtime accessor. Re-reads env each call so tests can control it. */
export function getProviderConfig(): ProviderConfig {
  return loadProviderConfig(process.env);
}

export function isLiveProviderExecutionAuthorized(): boolean {
  return LIVE_PROVIDER_EXECUTION_AUTHORIZED;
}

/** Returns true only when every declared credential variable is non-empty. */
export function hasProviderCredentials(provider: ProviderId, env: Env = process.env): boolean {
  return CREDENTIAL_ENV_KEYS[provider].every((key) => hasValue(env, key));
}

const PROVIDER_CHANNELS: Record<ProviderId, readonly string[]> = {
  MPESA: ['M-Pesa'],
  EMOLA: ['e-Mola'],
  MKESH: ['mKesh'],
  CARD: ['Visa', 'Mastercard'],
  BANK_TRANSFER: ['Bank transfer'],
  PAYPAL: ['PayPal'],
};

/**
 * Reports the honest readiness classification for each provider entry.
 *
 * `sandboxAvailable` means the deterministic sandbox adapter can be used. It
 * never means the channel is live. `integrationVerified` requires an explicit
 * operator-set flag; no adapter can promote itself. Live execution remains
 * hard-disabled, so `productionReady` is always false in this workstream.
 */
export function getProviderReadiness(env: Env = process.env): ProviderReadiness[] {
  const config = loadProviderConfig(env);

  return config.providers.map((provider) => {
    const missing = CREDENTIAL_ENV_KEYS[provider.id].filter((key) => !hasValue(env, key));
    const credentialsPresent = missing.length === 0;
    const integrationVerified = hasValue(env, PROVIDER_VERIFIED_ENV_KEYS[provider.id])
      && env[PROVIDER_VERIFIED_ENV_KEYS[provider.id]]?.trim().toLowerCase() === 'true';

    const reasons: string[] = [];
    if (!credentialsPresent) {
      reasons.push(`Missing credentials: ${missing.join(', ')}`);
    }
    if (!integrationVerified) {
      reasons.push('Integration contract/callback behaviour not verified against provider documentation');
    }
    if (!config.liveExecutionAuthorized) {
      reasons.push('Live provider execution is not authorized');
    }

    const classification: ProviderReadinessClassification = credentialsPresent
      ? (integrationVerified ? 'VERIFIED_INTEGRATION' : 'CONFIGURED_UNVERIFIED')
      : 'SANDBOX_ONLY';

    return {
      id: provider.id,
      channels: PROVIDER_CHANNELS[provider.id],
      requestedMode: provider.requestedMode,
      effectiveMode: provider.mode,
      sandboxAvailable: true,
      credentialsPresent,
      credentialsMissing: missing,
      integrationVerified,
      liveExecutionAuthorized: config.liveExecutionAuthorized,
      productionReady:
        config.liveExecutionAuthorized && credentialsPresent && integrationVerified,
      classification,
      reasons,
    };
  });
}

/**
 * Reads provider credentials for a future adapter. Returns null in I-7.2.1
 * because live execution is not authorized, so no credential is ever handed
 * to application code. The values are never logged or serialised.
 */
export function readProviderCredentials(
  provider: ProviderId,
  env: Env = process.env,
): ProviderCredentials | null {
  if (!isLiveProviderExecutionAuthorized()) return null;

  if (!hasProviderCredentials(provider, env)) return null;

  return {
    provider,
    apiKey: env[`${provider}_API_KEY`] ?? env[`${provider}_CLIENT_ID`],
    apiSecret: env[`${provider}_API_SECRET`] ?? env[`${provider}_CLIENT_SECRET`],
    publicKey: env[`${provider}_PUBLIC_KEY`],
    serviceProviderCode: env[`${provider}_SERVICE_PROVIDER_CODE`],
    passkey: env[`${provider}_PASSKEY`],
  };
}

// NexCargo I-8 Stage D - WP-4 durable client outbox.
//
// MOD-008 §4.4/§5.2/§5.3 require field events to be queued locally while
// connectivity is lost, replayed in capture order when connectivity returns, and
// retained until the server confirms or permanently rejects them. This module is
// deliberately framework-agnostic: it depends on a minimal Storage-like adapter
// (defaulting to localStorage when one exists), so it can be used by the future
// mobile client without adding a mobile framework or a second server pipeline.
//
// The outbox never decides business validity. It only stores, orders, retries and
// prunes; the server response is authoritative (server-authority rule §7.3).

export type OutboxEventStatus =
  | 'PENDING'
  | 'IN_PROGRESS'
  | 'SYNCED'
  | 'CONFLICT_DETECTED'
  | 'REJECTED';

export interface OutboxEvent {
  clientEventId: string;
  trackingId: string;
  latitude: number;
  longitude: number;
  /** Device capture time, ISO-8601. */
  timestamp: string;
  sequenceNumber?: number;
  speedKmh?: number;
  headingDegrees?: number;
  accuracyMeters?: number;
  batteryLevel?: number;
  status: OutboxEventStatus;
  attempts: number;
  createdAt: string;
  lastAttemptAt?: string;
  lastError?: string;
}

export interface OutboxStorage {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

export interface OutboxResult {
  clientEventId: string;
  status: 'ACCEPTED' | 'DUPLICATE' | 'REJECTED' | 'RETRYABLE';
  code?: string;
  message?: string;
}

export interface OutboxFlushSummary {
  sent: number;
  synced: number;
  retryable: number;
  rejected: number;
  remaining: number;
}

export interface OfflineOutboxOptions {
  maxItems?: number;
  maxAgeMs?: number;
  maxRetries?: number;
}

const DEFAULT_KEY = 'nexcargo.mod008.offline.outbox';
const DEFAULT_MAX_ITEMS = 500;
const DEFAULT_MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000;
const DEFAULT_MAX_RETRIES = 5;

function memoryStorage(): OutboxStorage {
  const values = new Map<string, string>();
  return {
    getItem: (key) => values.get(key) ?? null,
    setItem: (key, value) => { values.set(key, value); },
    removeItem: (key) => { values.delete(key); },
  };
}

let fallbackStorage: OutboxStorage | null = null;

/** Use localStorage when the host provides it, otherwise a private in-memory store. */
export function defaultOutboxStorage(): OutboxStorage {
  const candidate = (globalThis as { localStorage?: OutboxStorage }).localStorage;
  if (candidate && typeof candidate.getItem === 'function') {
    return candidate;
  }
  if (!fallbackStorage) fallbackStorage = memoryStorage();
  return fallbackStorage;
}

export class OfflineOutbox {
  private readonly key: string;
  private readonly storage: OutboxStorage;
  private readonly maxItems: number;
  private readonly maxAgeMs: number;
  private readonly maxRetries: number;

  constructor(storage?: OutboxStorage, key = DEFAULT_KEY, options: OfflineOutboxOptions = {}) {
    this.storage = storage ?? defaultOutboxStorage();
    this.key = key;
    this.maxItems = options.maxItems ?? DEFAULT_MAX_ITEMS;
    this.maxAgeMs = options.maxAgeMs ?? DEFAULT_MAX_AGE_MS;
    this.maxRetries = options.maxRetries ?? DEFAULT_MAX_RETRIES;
  }

  /** Queue a newly captured event. Re-queuing the same event id is idempotent. */
  enqueue(
    event: Omit<OutboxEvent, 'status' | 'attempts' | 'createdAt'>,
    now = new Date(),
  ): OutboxEvent {
    const events = this.load();
    const existing = events.find((candidate) => candidate.clientEventId === event.clientEventId);
    if (existing) {
      return existing;
    }

    const queued: OutboxEvent = {
      ...event,
      status: 'PENDING',
      attempts: 0,
      createdAt: now.toISOString(),
    };
    events.push(queued);
    this.save(events, now);
    return queued;
  }

  /** All events, newest capture last. */
  all(): OutboxEvent[] {
    return this.sort(this.load());
  }

  /** Events that still need to reach the server, in deterministic capture order. */
  pending(): OutboxEvent[] {
    return this.sort(this.load().filter((event) => event.status === 'PENDING'));
  }

  size(): number {
    return this.load().length;
  }

  markInProgress(clientEventIds: string[], now = new Date()): void {
    const ids = new Set(clientEventIds);
    const events = this.load().map((event) => ids.has(event.clientEventId)
      ? { ...event, status: 'IN_PROGRESS' as const, lastAttemptAt: now.toISOString() }
      : event);
    this.save(events, now);
  }

  markSynced(clientEventId: string, now = new Date()): void {
    this.update(clientEventId, (event) => ({ ...event, status: 'SYNCED', lastError: undefined }), now);
  }

  markRejected(clientEventId: string, reason: string, now = new Date()): void {
    this.update(clientEventId, (event) => ({ ...event, status: 'REJECTED', lastError: reason }), now);
  }

  /**
   * Retain a retryable event. Retries are bounded: after maxRetries the event is
   * moved to CONFLICT_DETECTED so it is kept for an operator/manual resolution
   * rather than retried forever.
   */
  markRetry(clientEventId: string, reason: string, now = new Date()): void {
    this.update(clientEventId, (event) => {
      const attempts = event.attempts + 1;
      return {
        ...event,
        attempts,
        lastAttemptAt: now.toISOString(),
        lastError: reason,
        status: attempts >= this.maxRetries ? 'CONFLICT_DETECTED' : 'PENDING',
      };
    }, now);
  }

  /**
   * Send pending events through the caller's transport and apply the server's
   * per-item verdict. Accepted and duplicate items are removed from the working
   * set; rejected items are terminal; retryable items stay queued.
   */
  async flush(
    send: (events: OutboxEvent[]) => Promise<OutboxResult[]>,
    batchSize = 50,
    now = new Date(),
  ): Promise<OutboxFlushSummary> {
    const batch = this.pending().slice(0, batchSize);
    if (batch.length === 0) {
      return { sent: 0, synced: 0, retryable: 0, rejected: 0, remaining: this.size() };
    }

    this.markInProgress(batch.map((event) => event.clientEventId), now);
    const results = await send(batch);
    const byId = new Map(results.map((result) => [result.clientEventId, result]));

    for (const event of batch) {
      const result = byId.get(event.clientEventId);
      if (!result) {
        this.markRetry(event.clientEventId, 'No server result for this event', now);
        continue;
      }
      if (result.status === 'ACCEPTED' || result.status === 'DUPLICATE') {
        this.markSynced(event.clientEventId, now);
      } else if (result.status === 'REJECTED') {
        this.markRejected(event.clientEventId, result.message ?? result.code ?? 'Rejected by server', now);
      } else {
        this.markRetry(event.clientEventId, result.message ?? result.code ?? 'Retryable server failure', now);
      }
    }

    const events = this.load();
    return {
      sent: batch.length,
      synced: events.filter((event) => event.status === 'SYNCED').length,
      retryable: events.filter((event) => event.status === 'PENDING').length,
      rejected: events.filter((event) => event.status === 'REJECTED' || event.status === 'CONFLICT_DETECTED').length,
      remaining: events.filter((event) => event.status !== 'SYNCED' && event.status !== 'REJECTED').length,
    };
  }

  /** Drop confirmed events past the retention window and bound the queue size. */
  prune(now = new Date()): void {
    this.save(this.load(), now);
  }

  private update(
    clientEventId: string,
    change: (event: OutboxEvent) => OutboxEvent,
    now: Date,
  ): void {
    const events = this.load().map((event) => event.clientEventId === clientEventId ? change(event) : event);
    this.save(events, now);
  }

  private sort(events: OutboxEvent[]): OutboxEvent[] {
    return [...events].sort((a, b) => {
      const delta = Date.parse(a.timestamp) - Date.parse(b.timestamp);
      if (delta !== 0) return delta;
      const sequence = (a.sequenceNumber ?? 0) - (b.sequenceNumber ?? 0);
      if (sequence !== 0) return sequence;
      return a.clientEventId.localeCompare(b.clientEventId);
    });
  }

  private load(): OutboxEvent[] {
    const raw = this.storage.getItem(this.key);
    if (!raw) return [];
    try {
      const parsed: unknown = JSON.parse(raw);
      return Array.isArray(parsed) ? parsed.filter(isOutboxEvent) : [];
    } catch {
      // Corrupt local state must not crash the field application.
      return [];
    }
  }

  private save(events: OutboxEvent[], now: Date): void {
    const cutoff = now.getTime() - this.maxAgeMs;

    let retained = events.filter((event) => {
      const terminal = event.status === 'SYNCED' || event.status === 'REJECTED';
      return !terminal || Date.parse(event.createdAt) >= cutoff;
    });

    if (retained.length > this.maxItems) {
      const removable = retained
        .filter((event) => event.status === 'SYNCED' || event.status === 'REJECTED')
        .sort((a, b) => Date.parse(a.createdAt) - Date.parse(b.createdAt));
      while (retained.length > this.maxItems && removable.length > 0) {
        const victim = removable.shift()!;
        retained = retained.filter((event) => event.clientEventId !== victim.clientEventId);
      }
      // Pending events are never dropped silently; if the bound is still exceeded
      // the oldest unsent events are the last resort, because an unbounded queue is
      // a storage failure of its own.
      while (retained.length > this.maxItems) {
        retained = retained.slice(1);
      }
    }

    this.storage.setItem(this.key, JSON.stringify(this.sort(retained)));
  }
}

function isOutboxEvent(value: unknown): value is OutboxEvent {
  if (!value || typeof value !== 'object') return false;
  const event = value as Record<string, unknown>;
  return typeof event.clientEventId === 'string'
    && typeof event.trackingId === 'string'
    && typeof event.latitude === 'number'
    && typeof event.longitude === 'number'
    && typeof event.timestamp === 'string'
    && typeof event.status === 'string'
    && typeof event.attempts === 'number'
    && typeof event.createdAt === 'string';
}

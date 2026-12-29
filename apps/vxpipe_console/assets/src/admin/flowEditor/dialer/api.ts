import { parseCallInspectionResponse } from "../../../callInspection";
import type { EditorFetch } from "../editor-api";
import type { SavedRevision } from "../editor-state";
import type { KeypadKey } from "../keypad-actions";
import { record, type ObjectValue } from "../validationFields";

export class DialerError extends Error {
  constructor(readonly status = 0, readonly code = "unavailable", readonly retryAfter?: number) {
    super("Could not confirm the requested test call operation.");
  }
  get denied() { return this.status === 401 || this.status === 403; }
}

const states = ["prepared", "starting", "active", "stopping", "ended"] as const;
const media = ["idle", "preparing", "awaiting_offer", "negotiating", "connecting", "connected", "interrupted", "stopping", "ended"] as const;
const outcomes = ["applied", "pending", "ignored", "failed", "unconfirmed"] as const;
export type KeyResult = { status: typeof outcomes[number]; reason?: string };
export type KeyCommand = { run_id: string; command_id: string; sequence: number; activation_id: string; key: KeypadKey };
export type StopReason = "cancelled" | "hangup";

function assertValid(value: unknown): asserts value {
  if (!value) throw new DialerError();
}

function oneOf<T extends string>(choices: readonly T[], value: unknown): T {
  const match = choices.find(item => value === item);
  if (!match) throw new DialerError();
  return match;
}

const count = (value: unknown): value is number => Number.isSafeInteger(value) && Number(value) >= 0;
const text = (value: unknown): value is string => typeof value === "string" && value.length > 0;
const instant = (value: unknown) => {
  assertValid(text(value) && Number.isFinite(Date.parse(value)));
  return Date.parse(value);
};

function outcome(value: ObjectValue): KeyResult {
  return { status: oneOf(outcomes, value.status), reason: text(value.reason) ? value.reason : undefined };
}

function readRun(data: ObjectValue, sent: number, draft: SavedRevision, id?: string) {
  const state = oneOf(states, data.state);
  assertValid(text(data.request_id) && data.request_id.length === 36 && (!id || data.request_id === id) &&
    typeof data.media_confirmed === "boolean" && (!data.media_confirmed || text(data.run_id)) &&
    draft.revision === data.revision && (data.run_id === null || text(data.run_id)) &&
    (data.caller_number === null || data.caller_number === "+1234567890") &&
    (state === "ended" || (state === "prepared" ? data.run_id === null : text(data.run_id))) &&
    (data.reason === null || text(data.reason)));
  // Compute deadlines from the server clock. Counting the whole round trip
  // against the remaining time prevents a delayed reply extending the lease.
  const offset = sent - instant(data.server_time);
  return {
    mediaConfirmed: data.media_confirmed,
    requestId: data.request_id, runId: data.run_id, state, reason: data.reason, callerNumber: data.caller_number,
    leaseUntil: data.lease_until === null ? null : instant(data.lease_until) + offset,
    expiresAt: instant(data.expires_at) + offset,
  };
}

function readObservation(data: ObjectValue, runId: string) {
  assertValid(data.run_id === runId && count(data.cursor) && count(data.revision) && data.revision > 0 &&
    record(data.snapshot) && typeof data.snapshot.usage_incomplete === "boolean");
  try {
    const snapshot = parseCallInspectionResponse(data.snapshot);
    assertValid(snapshot.call.id === runId && snapshot.incarnation !== null);
    return { cursor: data.cursor, revision: data.revision, serverTime: instant(data.server_time),
      usageIncomplete: data.snapshot.usage_incomplete, snapshot };
  } catch {
    // Drop decoder errors that could carry fields from a private transcript.
    throw new DialerError();
  }
}

export type DialerApi = ReturnType<ReturnType<typeof dialerClient>>;
export type Prepared = Awaited<ReturnType<DialerApi["prepare"]>>;
export type Run = ReturnType<typeof readRun>;
export type Status = Awaited<ReturnType<DialerApi["status"]>>;
export type Observation = ReturnType<typeof readObservation>;

export function dialerClient(tenant: string, csrf: string, fetch: EditorFetch) {
  const base = `/admin/api/tenants/${encodeURIComponent(tenant)}/flows`;
  return (editor: string, draft: SavedRevision) => {
    const url = `${base}/${encodeURIComponent(draft.flowId)}/dialer/`;
    async function send(operation: string, fields: ObjectValue, signal?: AbortSignal, timeout = 10_000) {
      const request = new AbortController();
      const abort = () => request.abort();
      signal?.addEventListener("abort", abort, { once: true });
      const timer = setTimeout(abort, timeout);
      try {
        signal?.throwIfAborted();
        const response = await fetch(url + operation, {
          method: "POST", cache: "no-store", credentials: "same-origin", redirect: "error", referrerPolicy: "no-referrer",
          signal: request.signal, keepalive: !signal,
          headers: { accept: "application/json", "content-type": "application/json", "x-csrf-token": csrf },
          body: JSON.stringify({ editor, revision: draft.revision, ...fields }),
        });
        const data: unknown = await response.json().catch(() => undefined);
        request.signal.throwIfAborted();
        if (!response.ok) {
          const error = record(data) && record(data.error) ? data.error : {};
          throw new DialerError(response.status, text(error.code) ? error.code : "unavailable",
            count(error.retry_after_seconds) ? error.retry_after_seconds : undefined);
        }
        assertValid(record(data));
        return data;
      } catch (error) {
        if (error instanceof DialerError) throw error;
        throw new DialerError();
      } finally {
        clearTimeout(timer);
        signal?.removeEventListener("abort", abort);
      }
    }

    async function control(operation: string, id: string, signal?: AbortSignal, fields: ObjectValue = {}) {
      const sent = Date.now();
      return readRun(await send(operation, { request_id: id, ...fields }, signal), sent, draft, id);
    }

    return {
      async prepare(signal: AbortSignal) {
        const sent = Date.now();
        const data = await send("prepare", {}, signal);
        const run = readRun(data, sent, draft);
        assertValid(run.state === "prepared" && text(data.binding));
        return { ...run, binding: data.binding };
      },
      start: (id: string, signal: AbortSignal) => control("start", id, signal),
      renew: (id: string, signal: AbortSignal) => control("renew", id, signal),
      stop: (id: string, reason: StopReason, signal?: AbortSignal) => control("stop", id, signal, { reason }),
      async status(id: string, signal: AbortSignal) {
        const sent = Date.now();
        const data = await send("status", { request_id: id }, signal);
        const run = readRun(data, sent, draft, id);
        const phase = oneOf(media, data.media);
        assertValid(typeof data.ready === "boolean" &&
          (text(data.activation_id) || (phase !== "connected" && data.activation_id === null)));
        return { ...run, media: phase, ready: data.ready, activationId: data.activation_id };
      },
      async offer(id: string, sdp: string, signal: AbortSignal): Promise<RTCSessionDescriptionInit> {
        const data = await send("offer", { request_id: id, sdp }, signal, 16_000);
        assertValid(data.type === "answer" && text(data.sdp));
        return { type: "answer", sdp: data.sdp };
      },
      async press(id: string, command: KeyCommand, signal: AbortSignal) {
        return outcome(await send("press", { request_id: id, ...command }, signal, 2000));
      },
      async keyStatus(id: string, command: string, signal: AbortSignal) {
        return outcome(await send("key_status", { request_id: id, command_id: command }, signal, 2000));
      },
      async observe(id: string, run: string, cursor: number | null, signal: AbortSignal) {
        return readObservation(await send("observe", { request_id: id, cursor }, signal, 16_000), run);
      },
      async leave(id: string, reason: StopReason) {
        await send("leave", { request_id: id, reason });
      },
      async discard(id: string) {
        await send("discard", { request_id: id });
      },
    };
  };
}

// A native prompt has no application timeout. Only renew the local check
// when necessary. The original click can never opt into newly bound effects.
export async function afterPermission(api: DialerApi, first: Prepared, signal: AbortSignal) {
  signal.throwIfAborted();
  if (first.expiresAt > Date.now() + 3000) return first;
  const recent = await api.prepare(signal);
  signal.throwIfAborted();
  if (first.binding !== recent.binding || first.callerNumber !== recent.callerNumber) {
    throw new DialerError(409, "stale_bindings");
  }
  return recent;
}

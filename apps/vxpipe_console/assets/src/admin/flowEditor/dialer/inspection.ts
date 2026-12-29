import type { CallDetailsReader } from "@vxpipe/core";
import { dialerReader } from "./reader";
import { DialerError, type DialerApi, type Observation } from "./api";

export type Review = {
  id: string;
  controller: {details: CallDetailsReader};
  usageIncomplete: boolean;
  reconnecting: boolean;
};
type Events = {
  update(review: Review): void;
  terminal(reason: string | null): void;
  gone(reason: "denied" | "expired" | "gone"): void;
};

/** Subscribe through the private observer. No public call history reader,
 * channel, tenant key or media transcript is part of this controller. */
export function privateInspection(api: Pick<DialerApi, "observe" | "discard">, requestId: string, runId: string,
  expiresAt: number, events: Events) {
  let revision = 0;
  let cursor: number | null = null;
  let closed = false;
  let finished = false;
  let sealed = false;
  let review: Review | undefined;
  let reader: ReturnType<typeof dialerReader> | undefined;
  let tick: ReturnType<typeof setInterval> | undefined;
  let request: AbortController | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = setTimeout(() => gone("expired"), Math.max(0, expiresAt - Date.now()));

  function close(discard = false) {
    if (closed) return;
    closed = true;
    clearTimeout(deadline);
    clearInterval(tick);
    reader = undefined;
    clearTimeout(timer);
    request?.abort();
    review = undefined;
    if (discard) void api.discard(requestId).catch(() => undefined);
  }

  function gone(reason: Parameters<Events["gone"]>[0]) {
    if (closed) return;
    close();
    events.gone(reason);
  }

  // A background tab can resume with promise completions ahead of timers.
  function available() {
    if (!closed && Date.now() >= expiresAt) gone("expired");
    return !closed;
  }

  function accept(value: Observation) {
    const {snapshot} = value;
    const previous = review?.controller.details.getSnapshot().incarnation;
    const terminal = snapshot.call.state === "ended" || snapshot.call.state === "failed";
    if (value.revision <= revision || value.cursor < (cursor ?? 0) || runId !== snapshot.call.id ||
        !snapshot.incarnation || (finished && !terminal) ||
        (previous && (previous.incarnationId !== snapshot.incarnation.incarnationId ||
          previous.roomId !== snapshot.incarnation.roomId))) return false;
    cursor = value.cursor;
    revision = value.revision;
    if (reader) reader.replace(snapshot, value.serverTime);
    else {
      reader = dialerReader(snapshot, value.serverTime);
      if (!terminal) tick = setInterval(() => { if (available()) reader?.tick(); }, 1000);
    }
    if (terminal) clearInterval(tick);
    const controller = review?.controller ?? {details: reader.details};
    review = { id: runId, controller, usageIncomplete: value.usageIncomplete, reconnecting: false };
    const notify = terminal && !finished;
    sealed = finished = terminal;
    events.update(review);
    if (notify && !closed) events.terminal(snapshot.call.terminalReason);
    return true;
  }

  async function read(baseline: boolean) {
    if (!available()) return;
    clearTimeout(timer);
    request?.abort();
    const current = new AbortController();
    request = current;
    let retry = false;
    try {
      const result = await api.observe(requestId, runId, baseline ? null : cursor, current.signal);
      if (current.signal.aborted) return;
      if (!available()) return;
      retry = !accept(result);
    } catch (error) {
      if (current.signal.aborted) return;
      if (error instanceof DialerError && error.denied) { gone("denied"); return; }
      if (!available()) return;
      if (error instanceof DialerError && error.status === 404) { gone("gone"); return; }
      if (review) events.update({ ...review, reconnecting: true });
      retry = true;
    }
    if (current.signal.aborted) return;
    // A current cursor holds on the server for up to ten seconds. Give
    // simultaneous facts a short window to coalesce. A sealed result only
    // needs periodic reauthorization and any final usage reconciliation.
    timer = setTimeout(() => void read(retry || sealed), retry || sealed ? 10_000 : 150);
  }

  function finish(reason: string | null) {
    if (!available() || finished) return;
    finished = true;
    clearInterval(tick);
    if (review && reader) {
      // The control path can end the call while the observer is offline.
      // Keep only authorized, final evidence until the sealed response arrives.
      const snapshot = reader.details.getSnapshot();
      reader.replace({
        ...snapshot,
        call: {...snapshot.call, state: "ended", terminalReason: reason},
        completeness: {...snapshot.completeness, state: "incomplete"},
      });
      review = {...review, usageIncomplete: true, reconnecting: true};
      events.update(review);
    }
    void read(true);
  }

  void read(true);
  return { expiresAt, close, finish, refresh: () => void read(true) };
}

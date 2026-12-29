import { DialerError, type DialerApi, type Prepared, type Run, type Status, type StopReason } from "./api";

type Control = Pick<DialerApi, "start" | "status" | "renew" | "stop" | "leave">;
export type LiveStatus = Status & { runId: string };
export type ReviewBinding = Pick<LiveStatus, "requestId" | "runId" | "expiresAt">;
type Events = {
  confirmed(binding: ReviewBinding): void;
  status(current: LiveStatus): void;
  ending(): void;
  terminal(reason: string | null): void;
};
type Phase = "new" | "starting" | "live" | "stopping" | "closed";

/** One server-issued request, including the interval before a run ID is known.
 * Start is never retried. Reconcile both ambiguous writes by request ID. */
export function reserveCaller(api: Control, prepared: Prepared, events: Events) {
  const id = prepared.requestId;
  let phase: Phase = "new";
  let runId: string | undefined;
  let leaseUntil = 0;
  let expiresAt = Infinity;
  let stopReason: StopReason = "cancelled";
  let failure: string | undefined;
  let transport = new AbortController();
  let checking = false;
  let confirmed = false;
  let connection = 0;
  let stopping = false;
  let limit: ReturnType<typeof setTimeout>;
  let refreshTimer: ReturnType<typeof setTimeout>;
  let renewal: ReturnType<typeof setTimeout>;

  function clear() {
    transport.abort();
    clearTimeout(limit);
    clearTimeout(renewal);
    clearTimeout(refreshTimer);
  }

  function terminal(reason: string | null) {
    if (phase === "closed") return;
    phase = "closed";
    clear();
    // Keep an independently confirmed remote end, even if a concurrent
    // renewal failed. A local error explains our own stop or cancellation.
    const local = reason === "cancelled" || reason === "hangup" || !reason;
    events.terminal(local ? failure ?? reason : reason);
  }

  function available() {
    if (phase === "closed" || phase === "new") return false;
    const now = Date.now();
    if (now >= expiresAt) terminal("expired");
    else if (now < leaseUntil) return true;
    else if (phase === "stopping") terminal("hangup_unconfirmed");
    else stop("cancelled", runId ? "abandoned" : "unavailable");
    return false;
  }

  function arm() {
    clearTimeout(limit);
    limit = setTimeout(available, Math.max(0, Math.min(leaseUntil, expiresAt) - Date.now()));
  }

  function bound(run: Run) {
    if (run.requestId !== id || (runId && run.runId !== runId) || run.callerNumber !== prepared.callerNumber) {
      if (phase === "stopping") terminal("unavailable");
      else stop("cancelled", "unavailable");
      return false;
    }
    if (run.runId) {
      runId = run.runId;
      expiresAt = Math.min(expiresAt, run.expiresAt);
    }
    if (!available()) return false;
    // A very short call can end without a single connected status reaching
    // this tab. The same transaction confirms media and retires the old review.
    if (!confirmed && runId && run.mediaConfirmed) {
      confirmed = true;
      events.confirmed({requestId: id, runId, expiresAt});
    }
    if (run.state === "ended") {
      terminal(run.reason);
      return false;
    }
    if (run.state === "stopping") {
      enterStopping();
      schedule(300);
      return false;
    }
    if (phase === "stopping") return true;
    if (!runId || !run.leaseUntil || run.state === "prepared") {
      stop("cancelled", "unavailable");
      return false;
    }
    leaseUntil = phase === "starting" ? run.leaseUntil : Math.max(leaseUntil, run.leaseUntil);
    if (phase === "starting") {
      phase = "live";
      renewal = setTimeout(renew, 15_000);
    }
    arm();
    return available();
  }

  function terminalError(error: unknown) {
    if (error instanceof DialerError && error.denied) terminal("revoked");
    else if (error instanceof DialerError && error.status === 404) terminal(runId ? "expired" : "unavailable");
    else return false;
    return true;
  }

  function schedule(ms: number) {
    clearTimeout(refreshTimer);
    refreshTimer = setTimeout(refresh, ms);
  }

  async function refresh() {
    if (checking || stopping || !available()) return;
    clearTimeout(refreshTimer);
    const path = connection;
    const {signal} = transport;
    checking = true;
    try {
      const current = await api.status(id, signal);
      if (signal.aborted || !bound(current)) return;
      if (phase === "stopping") {
        // Only a confirmed live or unconsumed request needs another stop.
        void requestStop();
        return;
      }
      // A brief ICE loss can be shorter than a status request. Reconfirm
      // the binding after recovery before making input available again.
      if (path !== connection) { schedule(0); return; }
      // Entry can open, arm a one-second menu and transfer before bot-ready.
      // Refresh its binding promptly without delaying or replaying a key.
      const interval = current.ready ? 1000 : 200;
      schedule(current.media === "connected" ? interval : 300);
      events.status({...current, runId: runId!, expiresAt});
    } catch (error) {
      if (!signal.aborted && !terminalError(error)) schedule(1000);
    } finally {
      if (!signal.aborted) checking = false;
    }
  }

  async function renew() {
    if (phase !== "live" || !available()) return;
    const {signal} = transport;
    try {
      const current = await api.renew(id, signal);
      if (!signal.aborted && bound(current)) renewal = setTimeout(renew, 15_000);
    } catch (error) {
      if (signal.aborted || terminalError(error)) return;
      if (error instanceof DialerError && error.status === 409) {
        stop("hangup", error.code);
        return;
      }
      renewal = setTimeout(renew, 5000);
    }
  }

  async function start() {
    if (phase !== "new") return;
    if (Date.now() >= prepared.expiresAt) { terminal("stale_revision"); return; }
    phase = "starting";
    // A focus or network notification cannot race the reservation transaction.
    checking = true;
    leaseUntil = Date.now() + 20_000;
    arm();
    const {signal} = transport;
    try {
      const run = await api.start(id, signal);
      if (signal.aborted || !bound(run)) return;
    } catch (error) {
      if (signal.aborted || terminalError(error)) return;
      if (error instanceof DialerError && error.status >= 400 && error.status < 500 && error.status !== 408) {
        terminal(error.code);
        return;
      }
    }
    checking = false;
    void refresh();
  }

  function enterStopping() {
    if (phase === "stopping") return;
    clear();
    transport = new AbortController();
    checking = false;
    phase = "stopping";
    leaseUntil = Date.now() + 45_000;
    arm();
    events.ending();
  }

  async function requestStop() {
    if (phase !== "stopping" || stopping || !available()) return;
    const {signal} = transport;
    stopping = true;
    try {
      const run = await api.stop(id, stopReason, signal);
      if (!signal.aborted && bound(run)) schedule(500);
    } catch (error) {
      if (!signal.aborted && !terminalError(error)) schedule(300);
    } finally {
      if (!signal.aborted) stopping = false;
    }
  }

  function stop(reason: StopReason, error?: string) {
    if (phase === "closed" || phase === "stopping") return;
    stopReason = reason;
    failure = error;
    enterStopping();
    void requestStop();
  }

  function close(reason: StopReason) {
    if (phase === "closed") return;
    phase = "closed";
    clear();
    // After unloading we may never get another turn to issue a second fetch.
    void api.leave(id, reason).catch(() => undefined);
  }

  function reconnected() {
    connection++;
    void refresh();
  }

  return { start, stop, close, refresh, reconnected, terminal, usable: () => phase === "live" && available() };
}

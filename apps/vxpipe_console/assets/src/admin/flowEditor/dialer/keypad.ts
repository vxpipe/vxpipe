import type { KeypadKey } from "../keypad-actions";
import { DialerError, type DialerApi, type KeyCommand, type KeyResult } from "./api";

function describe(key: KeypadKey, result: KeyResult) {
  switch (result.status) {
    case "pending": return `Key ${key} · Transfer pending.`;
    case "applied": return `Key ${key} applied.`;
    case "failed": return `Key ${key} failed.`;
    case "unconfirmed": return "";
    case "ignored":
      switch (result.reason) {
        case "stale_activation": return `Key ${key} ignored. The menu changed.`;
        case "opening_playing": return `Key ${key} ignored. The opening was still playing.`;
        case "transfer_in_progress": return `Key ${key} ignored. A transfer is already in progress.`;
        case "no_matching_action": return `Key ${key} has no action in this menu.`;
        case "no_active_participant": return `Key ${key} ignored. No one was handling the call yet.`;
        default: return `Key ${key} ignored.`;
      }
  }
}

/** Deliver once, in click order. Reading a receipt never holds the next press. */
export function dialerKeypad(api: Pick<DialerApi, "press" | "keyStatus">, id: string, runId: string,
  signal: AbortSignal, feedback: (text: string) => void, denied: () => void) {
  let sequence = 0;
  let sending = false;
  let latest = "";
  // At most twelve counters, including unresolved earlier presses that were
  // never recorded in the timeline. A later receipt can resolve its own press.
  const unconfirmed = new Map<KeypadKey, number>();
  function announce() {
    const total = [...unconfirmed.values()].reduce((sum, n) => sum + n, 0);
    if (!total) { feedback(latest); return; }
    const warning = total === 1 ? `Key ${unconfirmed.keys().next().value} unconfirmed.` : `${total} keys unconfirmed.`;
    feedback(latest ? latest + " " + warning : warning + " Check the call events before pressing again.");
  }
  const queue: KeyCommand[] = [];
  const timers = new Set<ReturnType<typeof setTimeout>>();
  signal.addEventListener("abort", () => {
    queue.length = 0;
    for (const timer of timers) clearTimeout(timer);
    timers.clear();
  }, {once: true});

  async function deliver(command: KeyCommand, reads = 0, misses = 0, wasUnconfirmed = false) {
    let result: KeyResult;
    try {
      result = reads > 0
        ? await api.keyStatus(id, command.command_id, signal)
        : await api.press(id, command, signal);
    } catch (error) {
      if (signal.aborted) return;
      if (error instanceof DialerError && error.denied) { denied(); return; }
      result = {status: "unconfirmed"};
    }
    if (signal.aborted) return;
    // Pending transfers may finish after several ring intervals, or the
    // completion event may be unavailable. Never poll for the life of the room.
    const exhausted = reads >= 16;
    if (exhausted && result.status === "pending") result = {status: "unconfirmed"};
    const uncertain = result.status === "unconfirmed";
    if (wasUnconfirmed !== uncertain) {
      const remaining = (unconfirmed.get(command.key) ?? 0) + (uncertain ? 1 : -1);
      if (remaining > 0) unconfirmed.set(command.key, remaining);
      else unconfirmed.delete(command.key);
    }
    if (command.sequence === sequence) latest = describe(command.key, result);
    if (command.sequence === sequence || wasUnconfirmed !== uncertain) announce();
    if (exhausted || (result.status !== "pending" && !uncertain) || (uncertain && misses >= 3)) return;
    const timer = setTimeout(() => {
      timers.delete(timer);
      void deliver(command, reads + 1, uncertain ? misses + 1 : 0, uncertain);
    }, uncertain ? 500 * (2 ** misses) : Math.min(8000, 1000 * (2 ** reads)));
    timers.add(timer);
  }

  async function sendNext() {
    sending = true;
    while (queue.length && !signal.aborted) {
      const command = queue.shift()!;
      await deliver(command);
    }
    sending = false;
  }

  return {
    press(key: KeypadKey, activation: string) {
      if (signal.aborted) return;
      const n = ++sequence;
      queue.push({ run_id: runId, command_id: `${n}.${crypto.randomUUID()}`, sequence: n, activation_id: activation, key });
      latest = `Sending key ${key}…`;
      announce();
      if (!sending) void sendNext();
    },
    interrupt() {
      if (queue.length) {
        latest = "Unsent keys cancelled. Press again when connected.";
        announce();
      }
      queue.length = 0;
    },
  };
}

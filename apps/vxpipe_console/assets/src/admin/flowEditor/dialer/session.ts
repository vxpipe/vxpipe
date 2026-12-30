import type { DialerPhase } from "../FlowDialer";
import type { SavedRevision } from "../editor-state";
import type { KeypadKey } from "../keypad-actions";
import type { dialerClient } from "./api";
import { callerAttempt, type Controls } from "./attempt";
import { privateInspection, type Review } from "./inspection";
import { openBrowserMedia } from "./media";
import { denied, expired, message } from "./messages";
import type { ReviewBinding } from "./reservation";

type State = Controls & {
  phase: DialerPhase;
  flowName?: string;
  error?: string;
  blocked?: string;
  inspection?: Review;
};
const idle: State = {
  phase: "ready", microphoneMuted: false, speakerMuted: false, playbackBlocked: false, interrupted: false,
};

/** The mounted editor owns one tab binding, at most one attempt and one visible result. */
export function dialerSession(bind: ReturnType<typeof dialerClient>, acquire = openBrowserMedia) {
  const listeners = new Set<() => void>();
  let state = idle;
  let editor: string | undefined;
  let attempt: ReturnType<typeof callerAttempt> | undefined;
  let review: ReturnType<typeof privateInspection> | undefined;
  let attached = false;

  function update(patch: Partial<State>, base = state) {
    const next = {...base, ...patch};
    // Resuming a suspended tab can deliver a user action or permission
    // callback before the inspection expiry timer gets a turn.
    if (next.inspection && (!review || Date.now() >= review.expiresAt)) next.inspection = undefined;
    if (base === state && (Object.keys(next) as (keyof State)[]).every(key => Object.is(state[key], next[key]))) return;
    state = next;
    listeners.forEach(listener => listener());
  }

  function clear(blocked?: string) {
    review?.close(!attempt || !attached);
    review = undefined;
    attempt?.close();
    attempt = undefined;
    editor = undefined;
    update({blocked}, idle);
  }

  function start(saved: SavedRevision, flowName: string) {
    if (attempt || state.blocked) return;
    if (typeof crypto.randomUUID !== "function") {
      update({error: message("unsupported", false)});
      return;
    }
    editor ??= crypto.randomUUID();
    const api = bind(editor, saved);
    attached = false;
    const current = callerAttempt(api, acquire, {
      controls: patch => update(patch),
      connecting: () => update({phase: "connecting"}),
      ending: () => update({phase: "ending"}),
      active: () => update({phase: "active"}),
      confirmed(status) {
        if (attached) return;
        attached = true;
        replaceReview(status);
      },
      terminal(reason, requestedHangup) {
        if (current !== attempt) return;
        attempt = undefined;
        if (reason === "revoked") { clear(denied); return; }
        if (!attached) {
          update({inspection: state.inspection, error: message(reason, false)}, idle);
          return;
        }
        if (reason === "expired") {
          review?.close();
          review = undefined;
          update({error: expired}, idle);
          return;
        }
        // End call closes the peer immediately. Gateway can observe that
        // disconnect before the stop request arrives. Keep its reason in the review.
        const error = requestedHangup && reason === "disconnected" ? undefined : message(reason, true);
        update({phase: "ended", error, interrupted: false, keyStatus: undefined, playbackBlocked: false});
        review?.finish(reason);
      },
    });

    function replaceReview(status: ReviewBinding) {
      review?.close(true);
      update({inspection: undefined});
      const next = privateInspection(api, status.requestId, status.runId, status.expiresAt, {
        update: inspection => update({inspection}),
        terminal: reason => current.sealed(reason),
        gone(reason) {
          review = undefined;
          if (reason === "denied") { clear(denied); return; }
          if (attempt === current) {
            current.sealed(reason === "expired" ? "expired" : "owner_lost");
          }
          if (attempt) update({inspection: undefined});
          else update({error: reason === "expired" ? expired : "This test call is no longer available."}, idle);
        },
      });
      review = next;
    }

    attempt = current;
    update({phase: "requesting", flowName, inspection: state.inspection}, idle);
    void current.begin();
  }

  return {
    getSnapshot: () => state,
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => { listeners.delete(listener); };
    },
    start,
    edit() {
      if (state.phase === "requesting") attempt?.stop();
      if (!attempt) update({inspection: state.inspection, blocked: state.blocked}, idle);
    },
    stop: () => attempt?.stop(),
    mute: () => attempt?.microphone(!state.microphoneMuted),
    speaker: () => attempt?.speaker(!state.speakerMuted && !state.playbackBlocked),
    press: (key: KeypadKey) => attempt?.press(key),
    refresh() {
      review?.refresh();
      attempt?.refresh();
    },
    revoke: () => clear(denied),
    leave: () => clear(),
  };
}

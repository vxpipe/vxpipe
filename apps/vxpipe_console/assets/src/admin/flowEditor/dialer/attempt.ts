import type { DialerCaller } from "../FlowDialer";
import type { KeypadKey } from "../keypad-actions";
import { afterPermission, type DialerApi, type Prepared } from "./api";
import { dialerKeypad } from "./keypad";
import type { CallerMedia, MediaEvent, openBrowserMedia } from "./media";
import { failureCode } from "./messages";
import { reserveCaller, type LiveStatus, type ReviewBinding } from "./reservation";

export type Controls = {
  caller?: DialerCaller;
  microphoneMuted: boolean;
  speakerMuted: boolean;
  playbackBlocked: boolean;
  interrupted: boolean;
  keyStatus?: string;
};
type Events = {
  controls(changes: Partial<Controls>): void;
  connecting(): void;
  confirmed(binding: ReviewBinding): void;
  active(): void;
  ending(): void;
  terminal(reason: string | null, requestedHangup: boolean): void;
};

/** The microphone, peer and keypad share a lifetime. Inspection can outlive them. */
export function callerAttempt(api: DialerApi, acquire: typeof openBrowserMedia, events: Events) {
  const local = new AbortController();
  const {signal} = local;
  let prepared: Prepared | undefined;
  let media: CallerMedia | undefined;
  let control: ReturnType<typeof reserveCaller> | undefined;
  let keys: ReturnType<typeof dialerKeypad> | undefined;
  let connected = false;
  let offered = false;
  let menu: string | undefined;
  let ended = false;
  let requestedHangup = false;

  function terminal(reason: string | null) {
    if (ended) return;
    ended = true;
    local.abort();
    keys = media = prepared = control = undefined;
    events.terminal(reason, requestedHangup);
  }

  function stop(error?: string) {
    if (ended || signal.aborted) return;
    requestedHangup = !!keys && error === undefined;
    if (control) control.stop(keys ? "hangup" : "cancelled", error);
    else {
      if (prepared) void api.leave(prepared.requestId, "cancelled").catch(() => undefined);
      terminal(error ?? "cancelled");
    }
  }

  function interrupted() {
    menu = undefined;
    keys?.interrupt();
    if (keys) events.controls({interrupted: true});
  }

  function mediaEvent(event: MediaEvent) {
    if (signal.aborted) return;
    switch (event.type) {
      case "failed": stop(event.reason); break;
      case "playback": events.controls({playbackBlocked: event.blocked}); break;
      case "connected":
        connected = true;
        control?.reconnected();
        break;
      case "disconnected":
        connected = false;
        interrupted();
        break;
    }
  }

  function fail(error: unknown) {
    if (signal.aborted) return;
    const reason = failureCode(error);
    if (reason === "revoked" && control) control.terminal(reason);
    else stop(reason);
  }

  function status(current: LiveStatus) {
    if (!media || signal.aborted) return;
    if (current.media === "awaiting_offer" && !offered) {
      offered = true;
      void media.connect(sdp => api.offer(current.requestId, sdp, signal)).catch(fail);
    }
    if (current.ready) media.expectReady();
    if (!connected || !offered || current.media !== "connected" || !current.activationId) {
      interrupted();
      return;
    }
    menu = current.activationId;
    if (!keys) {
      keys = dialerKeypad(api, current.requestId, current.runId, signal,
        keyStatus => events.controls({keyStatus}), () => control?.terminal("revoked"));
      events.confirmed(current);
      events.active();
    }
    events.controls({interrupted: false});
  }

  async function begin() {
    try {
      prepared = await api.prepare(signal);
      if (signal.aborted) return;
      events.controls({caller: prepared.callerNumber
        ? {kind: "phone", phoneNumber: prepared.callerNumber} : {kind: "webrtc"}});
      media = await acquire(signal, mediaEvent);
      if (signal.aborted) return;
      events.connecting();
      prepared = await afterPermission(api, prepared, signal);
      if (signal.aborted) return;
      control = reserveCaller(api, prepared, {
        status, terminal, confirmed: events.confirmed,
        ending() {
          local.abort();
          events.ending();
        },
      });
      void control.start();
    } catch (error) { fail(error); }
  }

  return {
    begin, stop,
    refresh() { void control?.refresh(); },
    sealed(reason: string | null) { control?.terminal(reason); },
    press(key: KeypadKey) {
      if (connected && menu && control?.usable() && !signal.aborted) keys?.press(key, menu);
    },
    microphone(muted: boolean) {
      if (!keys || !control?.usable() || signal.aborted) return;
      media?.microphone(muted);
      events.controls({microphoneMuted: muted});
    },
    speaker(muted: boolean) {
      if (!keys || !control?.usable() || signal.aborted) return;
      void media?.speaker(muted);
      events.controls({speakerMuted: muted});
    },
    close() {
      if (ended) return;
      ended = true;
      local.abort();
      if (control) control.close(keys ? "hangup" : "cancelled");
      else if (prepared) void api.leave(prepared.requestId, "cancelled").catch(() => undefined);
    },
  };
}

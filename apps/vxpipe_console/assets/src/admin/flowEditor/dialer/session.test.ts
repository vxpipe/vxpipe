import { afterEach, expect, test, vi } from "vitest";
import { dialerSession } from "./session";
import type { SavedRevision } from "../editor-state";
import { parseCallInspectionResponse } from "../../../callInspection";
import { DialerError, type DialerApi, type Observation, type Prepared, type Status } from "./api";
import { MediaFailure, type CallerMedia, type MediaEvent, type openBrowserMedia } from "./media";
import { attemptId, observation, runId, saved } from "./testFixtures";

function turn(ms = 1) { return vi.advanceTimersByTimeAsync(ms); }

function transport(id = attemptId, run = runId, caller: string | null = null) {
  const prepared: Prepared = {
    requestId: id, runId: null, callerNumber: caller, binding: "checked", state: "prepared", reason: null,
    mediaConfirmed: false, leaseUntil: null, expiresAt: Date.now() + 90_000,
  };
  const live: Status = {...prepared, state: "active", mediaConfirmed: true, runId: run, expiresAt: Date.now() + 3_600_000,
    leaseUntil: Date.now() + 45_000, media: "connected", activationId: "entry", ready: false};
  const awaiting: Status = {...live, mediaConfirmed: false, media: "awaiting_offer", activationId: null};
  const stopped: Status = {...live, mediaConfirmed: false, media: "ended", state: "ended", activationId: null, reason: "hangup"};
  const snapshot = parseCallInspectionResponse(observation.snapshot);
  snapshot.call.id = run;
  const baseline: Observation = {serverTime: Date.parse(observation.server_time), revision: 1, cursor: 1, usageIncomplete: false, snapshot};
  const api = {
    prepare: vi.fn<DialerApi["prepare"]>().mockResolvedValue(prepared),
    start: vi.fn<DialerApi["start"]>().mockResolvedValue({...awaiting, state: "starting"}),
    status: vi.fn<DialerApi["status"]>().mockResolvedValueOnce(awaiting).mockResolvedValue(live),
    offer: vi.fn<DialerApi["offer"]>().mockResolvedValue({type: "answer", sdp: "answer"}),
    press: vi.fn<DialerApi["press"]>().mockResolvedValue({status: "applied"}),
    keyStatus: vi.fn<DialerApi["keyStatus"]>(),
    renew: vi.fn<DialerApi["renew"]>().mockImplementation(async () => ({...live, leaseUntil: Date.now() + 45_000})),
    stop: vi.fn<DialerApi["stop"]>().mockResolvedValue(stopped),
    observe: vi.fn<DialerApi["observe"]>().mockResolvedValueOnce(baseline).mockImplementation(() => new Promise(() => {})),
    leave: vi.fn<DialerApi["leave"]>().mockResolvedValue(undefined),
    discard: vi.fn<DialerApi["discard"]>().mockResolvedValue(undefined),
  };
  return {api, prepared, live, stopped, baseline};
}

function setup() {
  vi.useFakeTimers();
  const first = transport();
  const bind = vi.fn<(tab: string, draft: SavedRevision) => DialerApi>().mockReturnValue(first.api);
  let emit!: (event: MediaEvent) => void;
  const media = {
    microphone: vi.fn<CallerMedia["microphone"]>(),
    speaker: vi.fn<CallerMedia["speaker"]>().mockResolvedValue(undefined),
    expectReady: vi.fn(),
    connect: vi.fn<CallerMedia["connect"]>().mockImplementation(async exchange => {
      await exchange("browser-offer");
      emit({type: "connected"});
    }),
  };
  const acquire = vi.fn<typeof openBrowserMedia>().mockImplementation(async (_signal, handle) => { emit = handle; return media; });
  const session = dialerSession(bind, acquire);
  const state = session.getSnapshot;
  function start() { session.start(saved, "First flow"); }
  return {...first, media, acquire, bind, session, state, start, event: (event: MediaEvent) => emit(event)};
}
afterEach(() => vi.useRealTimers());

test("a double start acquires one mic after the server check and enables Entry before agent readiness", async () => {
  const f = setup();
  expect(f.state().phase).toBe("ready");
  expect(f.api.prepare).not.toHaveBeenCalled();
  f.start();
  f.start();
  f.session.press("9");
  expect(f.state().phase).toBe("requesting");
  await turn(500);
  expect(f.api.prepare).toHaveBeenCalledOnce();
  expect(f.acquire).toHaveBeenCalledOnce();
  expect(f.api.start).toHaveBeenCalledOnce();
  expect(f.api.prepare.mock.invocationCallOrder[0]).toBeLessThan(f.acquire.mock.invocationCallOrder[0]);
  expect(f.acquire.mock.invocationCallOrder[0]).toBeLessThan(f.api.start.mock.invocationCallOrder[0]);
  expect(f.api.offer).toHaveBeenCalledExactlyOnceWith(attemptId, "browser-offer", expect.any(AbortSignal));
  expect(f.media.expectReady).not.toHaveBeenCalled();
  expect(f.state()).toMatchObject({phase: "active", caller: {kind: "webrtc"}, inspection: {id: runId}});
  f.session.press("1");
  await turn();
  expect(f.api.press).toHaveBeenCalledExactlyOnceWith(attemptId, expect.objectContaining({key: "1", activation_id: "entry", run_id: runId}), expect.any(AbortSignal));
  expect(f.state().keyStatus).toBe("Key 1 applied.");
  f.api.status.mockResolvedValue({...f.live, ready: true, activationId: "agent"});
  await turn(1000);
  expect(f.media.expectReady).toHaveBeenCalled();
  expect(f.api.offer).toHaveBeenCalledOnce();
  f.session.leave();
  expect(vi.getTimerCount()).toBe(0);
});

test("cancel, return to editor or leave during permission withdraw the attempt and ignore late answers", async () => {
  for (const action of ["stop", "edit", "leave"] as const) {
    const f = setup();
    let grant!: (media: CallerMedia) => void;
    f.acquire.mockImplementationOnce(() => new Promise(done => {grant = done;}));
    f.start();
    await turn(150_000);
    expect(f.state().phase).toBe("requesting");
    expect(f.api.start).not.toHaveBeenCalled();
    f.session[action]();
    grant(f.media);
    await turn();
    expect(f.acquire.mock.calls[0][0].aborted).toBe(true);
    expect(f.api.start).not.toHaveBeenCalled();
    expect(f.media.connect).not.toHaveBeenCalled();
    expect(f.state()).toMatchObject({phase: "ready"});
    expect(vi.getTimerCount()).toBe(0);
  }
});

test.each(["microphone_missing", "microphone_blocked", "microphone_busy"] as const)(
  "a %s error returns to ready without a room, with a working manual retry", async code => {
    const f = setup();
    f.acquire.mockRejectedValueOnce(new MediaFailure(code));
    f.start();
    await turn();
    expect(f.api.start).not.toHaveBeenCalled();
    expect(f.state()).toMatchObject({phase: "ready", error: expect.stringMatching(/microphone/i)});
    f.start();
    await turn(500);
    expect(f.state().phase).toBe("active");
    expect(f.api.prepare).toHaveBeenCalledTimes(2);
    f.session.leave();
  });

test("reject denied, unsupported and invalid revisions before opening the prompt", async () => {
  for (const [status, code, message] of [
    [403, "forbidden", /edit access/i], [422, "web_staff_unsupported", /staff/i], [422, "invalid_draft", /draft/i],
    [409, "preview_in_progress", /already have/i], [409, "stale_revision", /newer revision/i],
  ] as const) {
    const f = setup();
    f.api.prepare.mockRejectedValueOnce(new DialerError(status, code));
    f.start();
    await turn();
    expect(f.acquire).not.toHaveBeenCalled();
    expect(f.api.start).not.toHaveBeenCalled();
    expect(f.state().blocked ?? f.state().error).toMatch(message);
    f.session.leave();
  }
});

test("a permission grant after a change of bindings releases audio before admission", async () => {
  const f = setup();
  let grant!: (media: CallerMedia) => void;
  f.acquire.mockImplementationOnce(() => new Promise(done => {grant = done;}));
  f.api.prepare.mockResolvedValueOnce(f.prepared).mockResolvedValueOnce({...f.prepared, binding: "changed", requestId: "second"});
  f.start();
  await turn(92_000);
  grant(f.media);
  await turn();
  expect(f.api.prepare).toHaveBeenCalledTimes(2);
  expect(f.acquire.mock.calls[0][0].aborted).toBe(true);
  expect(f.api.start).not.toHaveBeenCalled();
  expect(f.state().error).toMatch(/changed/i);
  f.session.leave();
});

test("keys wait for usable local and server audio and stay off until fresh status after a disconnect", async () => {
  const f = setup();
  f.media.connect.mockImplementationOnce(async exchange => { await exchange("offer"); });
  f.start();
  await turn(500);
  expect(f.state().phase).toBe("connecting");
  f.session.press("#");
  f.event({type: "connected"});
  await turn(500);
  expect(f.state().phase).toBe("active");
  f.event({type: "disconnected"});
  expect(f.state().interrupted).toBe(true);
  f.session.press("#");
  f.event({type: "connected"});
  f.session.press("#");
  await turn(1100);
  expect(f.api.press).not.toHaveBeenCalled();
  expect(f.state().interrupted).toBe(false);
  f.session.press("6");
  expect(f.api.press).toHaveBeenCalledOnce();
  f.session.leave();
});

test("active media survives pane switches. Mute, blocked playback and the observer are independent", async () => {
  const f = setup();
  f.api.observe.mockReset().mockResolvedValueOnce(f.baseline).mockRejectedValue(new DialerError(503));
  f.start();
  await turn(1000);
  f.session.edit();
  f.session.mute();
  expect(f.media.microphone).toHaveBeenCalledWith(true);
  f.event({type: "playback", blocked: true});
  expect(f.state().playbackBlocked).toBe(true);
  f.session.speaker();
  expect(f.media.speaker).toHaveBeenCalledWith(false);
  f.event({type: "playback", blocked: false});
  f.session.speaker();
  expect(f.media.speaker).toHaveBeenLastCalledWith(true);
  expect(f.state()).toMatchObject({phase: "active", microphoneMuted: true, speakerMuted: true,
    playbackBlocked: false, inspection: {reconnecting: true}});
  f.session.press("6");
  expect(f.api.press).toHaveBeenCalledOnce();
  expect(f.api.stop).not.toHaveBeenCalled();
  f.session.leave();
});

test("a failed redial preserves the previous result. A new connected phone replaces it atomically", async () => {
  const f = setup();
  f.start();
  await turn(500);
  f.session.stop();
  expect(f.acquire.mock.calls[0][0].aborted).toBe(true);
  expect(f.state().phase).toBe("ending");
  await turn();
  expect(f.state()).toMatchObject({phase: "ended", inspection: {id: runId}});
  f.session.edit();
  const next = transport("retry", "new-run", "+1234567890");
  f.bind.mockImplementation(() => next.api);
  next.api.start.mockRejectedValueOnce(new DialerError(409, "preview_in_progress", 10));
  f.session.start({...saved, revision: 4}, "Updated");
  await turn();
  expect(f.state()).toMatchObject({phase: "ready", inspection: {id: runId}, error: expect.stringMatching(/already have/i)});
  f.session.start({...saved, revision: 4}, "Updated");
  expect(f.state().inspection?.id).toBe(runId);
  await turn(500);
  expect(f.state()).toMatchObject({phase: "active", caller: {kind: "phone", phoneNumber: "+1234567890"}, inspection: {id: "new-run"}, flowName: "Updated"});
  expect(f.bind.mock.calls[2][0]).toBe(f.bind.mock.calls[0][0]);
  expect(f.bind.mock.calls[2][1].revision).toBe(4);
  expect(f.api.discard).toHaveBeenCalledOnce();
  f.session.leave();
});

test("revoked inspection or caller access clears both sides immediately, even during previous review", async () => {
  for (const ended of [true, false]) {
    const f = setup();
    f.start();
    await turn(500);
    if (ended) { f.session.stop(); await turn(); }
    f.api.observe.mockRejectedValueOnce(new DialerError(403));
    f.session.refresh();
    await turn();
    expect(f.state().inspection).toBeUndefined();
    expect(f.state().blocked).toMatch(/edit access/i);
    expect(f.acquire.mock.calls[0][0].aborted).toBe(true);
    f.session.press("6");
    f.start();
    expect(f.api.prepare).toHaveBeenCalledOnce();
    expect(f.api.press).not.toHaveBeenCalled();
    expect(vi.getTimerCount()).toBe(0);
  }
});

test("the call deadline clears results while an older expiry cannot clear the next run", async () => {
  const f = setup();
  const expiry = Date.now() + 2000;
  f.api.start.mockResolvedValueOnce({...f.live, expiresAt: expiry});
  f.start();
  await turn(500);
  f.session.stop();
  await turn();
  f.session.edit();
  const newer = transport("new-attempt", "new-run");
  f.bind.mockImplementation(() => newer.api);
  f.session.start(saved, "Newer");
  await turn(2500);
  expect(f.state()).toMatchObject({phase: "active", inspection: {id: "new-run"}});
  f.session.leave();
  const g = setup();
  g.api.start.mockResolvedValueOnce({...g.live, expiresAt: Date.now() + 1500});
  g.start();
  await turn(1600);
  expect(g.state()).toMatchObject({phase: "ready", error: expect.stringMatching(/expired/i)});
  expect(g.state().inspection).toBeUndefined();
  expect(g.acquire.mock.calls[0][0].aborted).toBe(true);
  expect(vi.getTimerCount()).toBe(0);
});

test("closing the peer on End call can beat the stop request without showing a connection error", async () => {
  const f = setup();
  f.start();
  await turn(500);
  f.api.stop.mockResolvedValueOnce({...f.stopped, reason: "disconnected"});
  f.session.stop();
  expect(f.acquire.mock.calls[0][0].aborted).toBe(true);
  await turn();
  expect(f.state().phase).toBe("ended");
  expect(f.state().error).toBeUndefined();
  expect(f.state().inspection?.controller.details.getSnapshot().call.terminalReason).toBe("disconnected");
  f.session.leave();
});

test("an unsolicited disconnect on a new call still shows the connection error", async () => {
  const f = setup();
  f.start();
  await turn(500);
  f.session.stop();
  await turn();
  const next = transport("retry", "new-run");
  f.bind.mockReturnValue(next.api);
  f.start();
  await turn(500);
  next.api.status.mockResolvedValueOnce({...next.stopped, reason: "disconnected"});
  await turn(1000);
  expect(f.state()).toMatchObject({phase: "ended", error: "The audio connection ended."});
  f.session.leave();
});

test("a duration cutoff racing with End call retains the limit notice", async () => {
  const f = setup();
  f.start();
  await turn(500);
  f.api.stop.mockResolvedValueOnce({...f.stopped, reason: "limit"});
  f.session.stop();
  await turn();
  expect(f.state()).toMatchObject({phase: "ended", error: "The call reached its duration limit."});
  f.session.leave();
});

test("device failure, explicit stop and a late signal cannot release the same call twice", async () => {
  const f = setup();
  f.start();
  await turn(500);
  f.event({type: "failed", reason: "microphone_lost"});
  f.session.stop();
  f.event({type: "failed", reason: "media_failed"});
  await turn();
  expect(f.api.stop).toHaveBeenCalledOnce();
  expect(f.state().phase).toBe("ended");
  expect(f.state().error).toMatch(/microphone/i);
  f.session.leave();
  expect(f.state().inspection).toBeUndefined();
  expect(vi.getTimerCount()).toBe(0);
});

test("an old control response from before a disconnect cannot re-enable keypad input", async () => {
  const f = setup();
  f.start();
  await turn(500);
  let deliver!: (current: Status) => void;
  f.api.status.mockImplementationOnce(() => new Promise(resolve => {deliver = resolve;}))
    .mockImplementationOnce(() => new Promise(() => {}));
  f.session.refresh();
  f.event({type: "disconnected"});
  f.event({type: "connected"});
  deliver(f.live);
  await turn();
  expect(f.state().interrupted).toBe(true);
  f.session.press("5");
  expect(f.api.press).not.toHaveBeenCalled();
  f.session.leave();
});

test("leaving while a redial is being cancelled discards the original result too", async () => {
  const f = setup();
  f.start();
  await turn(500);
  f.session.stop();
  await turn();
  const next = transport("retry", "new-run");
  next.api.start.mockImplementationOnce(() => new Promise(() => {}));
  next.api.stop.mockImplementationOnce(() => new Promise(() => {}));
  f.bind.mockReturnValue(next.api);
  f.session.start(saved, "Retry");
  await turn();
  f.session.stop();
  f.session.leave();
  expect(f.api.discard).toHaveBeenCalledExactlyOnceWith(attemptId);
  expect(next.api.leave).toHaveBeenCalledExactlyOnceWith("retry", "cancelled");
  expect(vi.getTimerCount()).toBe(0);
});

test("a grant after loss of edit access never connects or keeps the device", async () => {
  const f = setup();
  let grant!: (media: CallerMedia) => void;
  f.acquire.mockImplementationOnce(() => new Promise(done => {grant = done;}));
  f.start();
  await turn(500);
  f.api.start.mockRejectedValueOnce(new DialerError(403, "forbidden"));
  grant(f.media);
  await turn();
  expect(f.acquire.mock.calls[0][0].aborted).toBe(true);
  expect(f.api.offer).not.toHaveBeenCalled();
  expect(f.state().blocked).toMatch(/edit access/i);
  expect(vi.getTimerCount()).toBe(0);
});

test("a delayed offer failure after cancellation cannot affect a newer attempt", async () => {
  const f = setup();
  let reject!: () => void;
  f.api.offer.mockImplementationOnce(() => new Promise((_, failure) => { reject = () => failure(new DialerError(403)); }));
  f.start();
  await turn(20);
  f.session.stop();
  await turn();
  const next = transport("retry", "new-run");
  f.bind.mockReturnValue(next.api);
  f.start();
  await turn(500);
  reject();
  await turn();
  expect(f.state()).toMatchObject({phase: "active", inspection: {id: "new-run"}});
  expect(next.api.stop).not.toHaveBeenCalled();
  f.session.leave();
});

test.each(["status", "stop"])("a short call confirmed only by %s still gets its own final review", async path => {
  const f = setup();
  const ended = {...f.stopped, mediaConfirmed: true};
  f.api.observe.mockReset().mockResolvedValue({...f.baseline,
    snapshot: {...f.baseline.snapshot, call: {...f.baseline.snapshot.call, state: "ended", terminalReason: "hangup"}}});
  if (path === "status") f.api.status.mockResolvedValue(ended);
  else {
    f.api.status.mockReset().mockImplementation(() => new Promise(() => {}));
    f.api.stop.mockResolvedValueOnce(ended);
  }
  const transitions: string[] = [];
  f.session.subscribe(() => transitions.push(f.state().phase));
  f.start();
  await turn(20);
  if (path === "stop") f.session.stop();
  await turn(350);
  expect(f.state()).toMatchObject({phase: "ended", inspection: {id: runId}});
  expect(transitions).not.toContain("active");
  f.session.leave();
});

test.each(["edit", "redial", "denial"])("a resumed tab cannot republish expired details on %s before timers run", async action => {
  const f = setup();
  f.start();
  await turn(500);
  f.session.stop();
  await turn();
  expect(f.state().inspection?.id).toBe(runId);
  let deny!: (error: Error) => void;
  if (action === "denial") {
    f.acquire.mockImplementationOnce(() => new Promise((_, no) => {deny = no;}));
    f.start();
    await turn();
  }
  vi.setSystemTime(new Date(Date.now() + 3_600_000));
  if (action === "edit") f.session.edit();
  if (action === "redial") f.start();
  if (action === "denial") {
    deny(new MediaFailure("microphone_blocked"));
    await Promise.resolve();
  }
  expect(f.state().inspection).toBeUndefined();
  f.session.leave();
});

test("an opening and a short Entry menu each get their current binding before bot-ready", async () => {
  const f = setup();
  f.api.status.mockResolvedValueOnce({...f.live, activationId: "waiting"})
    .mockResolvedValue({...f.live, activationId: "opening:entry"});
  f.start();
  await turn(250);
  expect(f.state().phase).toBe("active");
  f.session.press("5");
  await turn();
  expect(f.api.press.mock.calls[0][1].activation_id).toBe("opening:entry");
  f.api.status.mockResolvedValue(f.live);
  await turn(250);
  f.session.press("5");
  await turn();
  expect(f.api.press.mock.calls[1][1].activation_id).toBe("entry");
  expect(f.media.expectReady).not.toHaveBeenCalled();
  expect(f.api.press).toHaveBeenCalledTimes(2);
  f.api.status.mockResolvedValue({...f.live, ready: true, activationId: "agent"});
  await turn(250);
  expect(f.media.expectReady).toHaveBeenCalled();
  f.api.status.mockClear();
  await turn(900);
  expect(f.api.status).toHaveBeenCalledOnce();
  f.session.leave();
  expect(vi.getTimerCount()).toBe(0);
});

test("Entry ending after no input keeps the menu timeout in Call Details", async () => {
  const f = setup();
  f.start();
  await turn(10);
  f.api.status.mockResolvedValue({...f.stopped, mediaConfirmed: true, reason: "no_key_pressed"});
  await turn(1200);
  expect(f.state().phase).toBe("ended");
  expect(f.state().error).toBeUndefined();
  expect(f.state().inspection?.controller.details.getSnapshot().call.terminalReason).toBe("no_key_pressed");
  f.session.leave();
});

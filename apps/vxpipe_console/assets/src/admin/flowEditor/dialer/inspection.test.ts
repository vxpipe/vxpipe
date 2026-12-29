import { afterEach, expect, test, vi } from "vitest";
import { parseCallInspectionResponse } from "../../../callInspection";
import { DialerError, type DialerApi, type Observation } from "./api";
import { privateInspection, type Review } from "./inspection";
import { attemptId, observation, runId } from "./testFixtures";

function snapshot(revision: number, state: "running" | "ended" = "running", text = "Working…"): Observation {
  const snapshot = parseCallInspectionResponse(observation.snapshot);
  return { serverTime: Date.parse(observation.server_time), cursor: revision + 2, revision, usageIncomplete: false, snapshot: {
    ...snapshot, call: {...snapshot.call, state, terminalReason: state === "ended" ? "hangup" : null},
    timeline: [{id: "m", revision, kind: "message", value: {id: "m", occurredAt: snapshot.call.createdAt,
      participantId: "caller", text, state: text.endsWith("…") ? "streaming" : "final"}}],
  } };
}

function setup(lifetime = 3_600_000) {
  vi.useFakeTimers();
  const api = {observe: vi.fn<DialerApi["observe"]>(), discard: vi.fn<DialerApi["discard"]>().mockResolvedValue(undefined)};
  const update = vi.fn<(review: Review) => void>();
  const terminal = vi.fn();
  const gone = vi.fn();
  const start = () => privateInspection(api, attemptId, runId, Date.now() + lifetime, { update, terminal, gone });
  return {api, update, terminal, gone, start, current: () => update.mock.calls.at(-1)![0]};
}
afterEach(() => vi.useRealTimers());

test("a private baseline subscribes with its own cursor and replaces partial text in place", async () => {
  const f = setup();
  f.api.observe.mockResolvedValueOnce(snapshot(1)).mockResolvedValueOnce(snapshot(2, "running", "Working now."))
    .mockImplementation(() => new Promise(() => {}));
  const inspection = f.start();
  await vi.advanceTimersByTimeAsync(1);
  const old = f.current().controller.details;
  expect(old.getSnapshot().timeline[0].value).toMatchObject({text: "Working…"});
  await vi.advanceTimersByTimeAsync(1000);
  expect(f.api.observe.mock.calls.slice(0, 3).map(([, , cursor]) => cursor)).toEqual([null, 3, 4]);
  const current = f.current();
  expect(Object.keys(current.controller)).toEqual(["details"]);
  expect(current.controller.details).toBe(old);
  expect(old.getSnapshot().timeline).toHaveLength(1);
  expect(old.getSnapshot().timeline[0].value).toMatchObject({text: "Working now."});
  inspection.close(true);
  expect(f.api.discard).toHaveBeenCalledExactlyOnceWith(attemptId);
  expect(f.api.observe.mock.calls[2][3].aborted).toBe(true);
});

test("reconnect discards a late baseline and never changes the run, incarnation or revision", async () => {
  const f = setup();
  let resolve!: (value: Observation) => void;
  f.api.observe.mockImplementationOnce(() => new Promise(done => { resolve = done; })).mockResolvedValueOnce(snapshot(4));
  const inspection = f.start();
  inspection.refresh();
  await vi.advanceTimersByTimeAsync(1);
  resolve(snapshot(5, "running", "Old connection"));
  await vi.advanceTimersByTimeAsync(1);
  for (const invalid of ["older", "incarnation", "room", "other-run"]) {
    const next = snapshot(invalid === "older" ? 2 : 6, "running", "Invalid " + invalid);
    if (invalid === "incarnation") next.snapshot.incarnation!.incarnationId = "other";
    if (invalid === "room") next.snapshot.incarnation!.roomId = "other";
    if (invalid === "other-run") next.snapshot.call.id = "other";
    f.api.observe.mockResolvedValueOnce(next);
    inspection.refresh();
    await vi.advanceTimersByTimeAsync(1);
    expect(f.current().controller.details.getSnapshot().timeline[0].value).toMatchObject({text: "Working…"});
  }
  inspection.close();
});

test("failure keeps the last filtered result, retries a baseline after ten seconds and marks incomplete usage", async () => {
  const f = setup();
  f.api.observe.mockResolvedValueOnce(snapshot(1)).mockRejectedValueOnce(new DialerError(503))
    .mockResolvedValueOnce({...snapshot(2), usageIncomplete: true}).mockImplementation(() => new Promise(() => {}));
  const inspection = f.start();
  await vi.advanceTimersByTimeAsync(2000);
  expect(f.current().reconnecting).toBe(true);
  expect(f.api.observe).toHaveBeenCalledTimes(2);
  expect(f.gone).not.toHaveBeenCalled();
  await vi.advanceTimersByTimeAsync(9000);
  expect(f.api.observe.mock.calls[2][2]).toBeNull();
  expect(f.current()).toMatchObject({reconnecting: false, usageIncomplete: true});
  inspection.close();
});

test("hangup during an outage removes live-only text until the sealed authorized result arrives", async () => {
  const f = setup();
  f.api.observe.mockResolvedValueOnce(snapshot(1)).mockRejectedValueOnce(new DialerError())
    .mockResolvedValueOnce(snapshot(2, "ended", "Done.")).mockResolvedValueOnce(snapshot(3, "running"));
  const inspection = f.start();
  await vi.advanceTimersByTimeAsync(1);
  inspection.finish("hangup");
  await vi.advanceTimersByTimeAsync(1);
  const details = f.current().controller.details;
  expect(details.getSnapshot()).toMatchObject({call: {state: "ended"}, timeline: [], completeness: {state: "incomplete"}});
  inspection.refresh();
  await vi.advanceTimersByTimeAsync(1);
  expect(details.getSnapshot().timeline[0].value).toMatchObject({text: "Done."});
  expect(details.getSnapshot().completeness.state).toBe("complete");
  inspection.refresh();
  await vi.advanceTimersByTimeAsync(1);
  expect(details.getSnapshot().call.state).toBe("ended");
  inspection.close();
});

test("a terminal snapshot releases media immediately and review still checks access", async () => {
  const f = setup();
  f.api.observe.mockResolvedValueOnce(snapshot(1, "ended")).mockRejectedValueOnce(new DialerError(403));
  f.start();
  await vi.advanceTimersByTimeAsync(1);
  expect(f.terminal).toHaveBeenCalledExactlyOnceWith("hangup");
  expect(f.current().controller.details.getSnapshot().timeline).toEqual([]);
  await vi.advanceTimersByTimeAsync(10_000);
  expect(f.gone).toHaveBeenCalledExactlyOnceWith("denied");
  expect(vi.getTimerCount()).toBe(0);
});

test.each([401, 403, 404])("on %i clear the review and ignore an older in-flight response", async status => {
  const f = setup();
  let resolve!: (value: Observation) => void;
  f.api.observe.mockImplementationOnce(() => new Promise(done => {resolve = done;}))
    .mockRejectedValueOnce(new DialerError(status));
  const inspection = f.start();
  inspection.refresh();
  await vi.advanceTimersByTimeAsync(1);
  resolve(snapshot(2));
  await vi.advanceTimersByTimeAsync(100);
  expect(f.gone).toHaveBeenCalledExactlyOnceWith(status === 404 ? "gone" : "denied");
  expect(f.update).not.toHaveBeenCalled();
  expect(vi.getTimerCount()).toBe(0);
});

test("expiry interrupts a long poll and a closed older result cannot later clear a new one", async () => {
  const f = setup(1000);
  f.api.observe.mockImplementation(() => new Promise(() => {}));
  const old = f.start();
  await vi.advanceTimersByTimeAsync(1);
  old.close();
  f.start();
  await vi.advanceTimersByTimeAsync(999);
  expect(f.gone).not.toHaveBeenCalled();
  await vi.advanceTimersByTimeAsync(1);
  expect(f.gone).toHaveBeenCalledExactlyOnceWith("expired");
  expect(f.api.observe.mock.calls.every(([, , , signal]) => signal.aborted)).toBe(true);
  expect(vi.getTimerCount()).toBe(0);
});

test.each(["failure", "finish"])("a suspended tab cannot republish expired details on %s before its timer runs", async cause => {
  const f = setup(10_000);
  let reject!: () => void;
  f.api.observe.mockResolvedValueOnce(snapshot(1))
    .mockImplementationOnce(() => new Promise((_, failure) => { reject = () => failure(new DialerError(503)); }));
  const inspection = f.start();
  await vi.advanceTimersByTimeAsync(500);
  expect(f.update).toHaveBeenCalledOnce();
  vi.setSystemTime(Date.now() + 11_000);
  if (cause === "failure") reject();
  else inspection.finish("remote_ended");
  await Promise.resolve();
  await Promise.resolve();
  expect(f.update).toHaveBeenCalledOnce();
  expect(f.gone).toHaveBeenCalledExactlyOnceWith("expired");
  expect(vi.getTimerCount()).toBe(0);
});

test("live duration follows the server clock while observation waits and freezes when the call ends", async () => {
  // Six seconds in transit before reservation counts against local expiry.
  // Elapsed time still starts at the server's admission point.
  const f = setup(3_594_000);
  f.api.observe.mockResolvedValueOnce(snapshot(1)).mockImplementation(() => new Promise(() => {}));
  const inspection = f.start();
  await vi.advanceTimersByTimeAsync(1);
  const details = f.current().controller.details;
  const changed = vi.fn();
  const unsubscribe = details.subscribe(changed);
  const initial = details.getSnapshot();
  await vi.advanceTimersByTimeAsync(2100);
  expect(details.getSnapshot().call.durationMs).toBe(2000);
  expect(details.getSnapshot().timeline).toBe(initial.timeline);
  expect(changed).toHaveBeenCalledTimes(2);
  inspection.finish("hangup");
  await vi.advanceTimersByTimeAsync(2000);
  expect(details.getSnapshot().call.durationMs).toBe(2000);
  const final = snapshot(2, "ended");
  final.snapshot.call.durationMs = 2150;
  f.api.observe.mockResolvedValueOnce(final);
  inspection.refresh();
  await vi.advanceTimersByTimeAsync(2000);
  expect(details.getSnapshot().call.durationMs).toBe(2150);
  unsubscribe();
  inspection.close();
  expect(vi.getTimerCount()).toBe(0);
});

test.each(["server", "local"])("%s hangup clears connected participants without inventing joins", async end => {
  const f = setup();
  const value = snapshot(1, end === "server" ? "ended" : "running");
  const states = ["speaking", "listening", "left", "inactive"] as const;
  value.snapshot.participants = states.map(state => ({id: state, revision: 1, value: {
    id: state, role: "agent", state, name: state, description: null, systemPrompt: null,
    transferPolicies: [], capabilities: [], tools: [],
  }}));
  f.api.observe.mockResolvedValueOnce(value).mockImplementation(() => new Promise(() => {}));
  const inspection = f.start();
  await vi.advanceTimersByTimeAsync(1);
  if (end === "local") inspection.finish("hangup");
  const displayed = f.current().controller.details.getSnapshot().participants;
  expect(displayed.map(p => p.value.state)).toEqual(["left", "left", "left", "inactive"]);
  inspection.close();
});

test("show a transfer key once before its same-time effects while preserving the original facts", async () => {
  const f = setup();
  const value = snapshot(1);
  const trigger = {type: "dtmf", eventId: "six", pressedBy: "caller", key: "6"} as const;
  const transfer = (id: string, sequence: number) => ({id, sourceSequence: sequence, revision: sequence,
    kind: "activity", value: {kind: "transfer", id, text: id, occurredAt: value.snapshot.call.createdAt, trigger}} as const);
  const key = (id: string, sequence: number, eventId = id) => ({id, sourceSequence: sequence, revision: sequence,
    kind: "activity", value: {kind: "call", id, text: id, occurredAt: value.snapshot.call.createdAt,
      keypad: {key: "6", eventId, pressedBy: "caller", outcome: {status: "applied", action: "Transfer to Billing"}}}} as const);
  value.snapshot.timeline = [key("previous", 1), transfer("started", 2), transfer("completed", 3),
    key("key", 4, "six"), key("unrelated", 5)];
  f.api.observe.mockResolvedValueOnce(value);
  const inspection = f.start();
  await vi.advanceTimersByTimeAsync(1);
  const timeline = f.current().controller.details.getSnapshot().timeline;
  expect(timeline.map(item => item.sourceSequence)).toEqual([1, 4, 2, 3, 5]);
  expect(value.snapshot.timeline.map(item => item.sourceSequence)).toEqual([1, 2, 3, 4, 5]);

  const later = key("key", 4, "six");
  const distinct = snapshot(2);
  distinct.snapshot.timeline = [transfer("started", 2),
    {...later, value: {...later.value, occurredAt: "2026-01-01T04:30:01Z"}}];
  f.api.observe.mockResolvedValueOnce(distinct);
  inspection.refresh();
  await vi.advanceTimersByTimeAsync(1);
  expect(f.current().controller.details.getSnapshot().timeline.map(item => item.id)).toEqual(["started", "key"]);
  inspection.close();
});

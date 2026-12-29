import { afterEach, expect, test, vi } from "vitest";
import { DialerError, type DialerApi, type Prepared, type Run, type Status } from "./api";
import { reserveCaller } from "./reservation";
import { attemptId, runId } from "./testFixtures";

function setup(lifetime = 3_600_000) {
  vi.useFakeTimers();
  const prepared: Prepared = {
    requestId: attemptId, runId: null, callerNumber: null, binding: "checked", state: "prepared", reason: null,
    mediaConfirmed: false, leaseUntil: null, expiresAt: Date.now() + 90_000,
  };
  const admitted: Run = {...prepared, state: "starting", runId, expiresAt: Date.now() + lifetime, leaseUntil: Date.now() + 45_000};
  const active: Status = {...admitted, state: "active", media: "connected", activationId: "menu", ready: false};
  const stopped: Status = {...active, media: "ended", state: "ended", activationId: null, reason: "hangup"};
  const events = {confirmed: vi.fn(), status: vi.fn(), ending: vi.fn(), terminal: vi.fn()};
  const api = {
    start: vi.fn<DialerApi["start"]>().mockResolvedValue(admitted),
    status: vi.fn<DialerApi["status"]>().mockResolvedValue(active),
    renew: vi.fn<DialerApi["renew"]>().mockImplementation(async () => ({...active, leaseUntil: Date.now() + 45_000})),
    stop: vi.fn<DialerApi["stop"]>().mockResolvedValue(stopped),
    discard: vi.fn<DialerApi["discard"]>().mockResolvedValue(undefined),
    leave: vi.fn<DialerApi["leave"]>().mockResolvedValue(undefined),
  };
  const reservation = reserveCaller(api, prepared, events);
  return {api, events, reservation, prepared, admitted, active, stopped};
}
afterEach(() => vi.useRealTimers());

test("a lost start acknowledgement reconciles the original request once, even across a transient outage", async () => {
  const {api, events, reservation} = setup();
  api.start.mockRejectedValueOnce(new DialerError());
  api.status.mockRejectedValueOnce(new DialerError(503));
  reservation.start();
  reservation.start();
  await vi.advanceTimersByTimeAsync(2000);
  expect(api.start).toHaveBeenCalledOnce();
  expect(api.status.mock.calls.every(([id]) => id === attemptId)).toBe(true);
  expect(events.status).toHaveBeenCalledWith(expect.objectContaining({runId, media: "connected"}));
  expect(events.terminal).not.toHaveBeenCalled();
  reservation.stop("hangup");
  await vi.advanceTimersByTimeAsync(5);
  expect(events.terminal).toHaveBeenCalledExactlyOnceWith("hangup");
  expect(vi.getTimerCount()).toBe(0);
});

test("cancel before an ID is known closes the prepared attempt and ignores a late start", async () => {
  const {api, events, reservation, admitted, prepared} = setup();
  let resolve!: (run: Run) => void;
  api.start.mockImplementationOnce(() => new Promise(done => { resolve = done; }));
  api.stop.mockResolvedValueOnce({...prepared, state: "ended", reason: "cancelled"});
  reservation.start();
  reservation.stop("cancelled");
  reservation.stop("cancelled");
  await vi.advanceTimersByTimeAsync(1);
  resolve(admitted);
  await vi.advanceTimersByTimeAsync(100);
  expect(api.stop).toHaveBeenCalledExactlyOnceWith(attemptId, "cancelled", expect.any(AbortSignal));
  expect(api.start.mock.calls[0][1].aborted).toBe(true);
  expect(api.status).not.toHaveBeenCalled();
  expect(events.status).not.toHaveBeenCalled();
  expect(events.terminal).toHaveBeenCalledExactlyOnceWith("cancelled");
  expect(vi.getTimerCount()).toBe(0);
});

test("a prepared status after an ambiguous start is fenced by cancellation", async () => {
  const {api, events, reservation, prepared} = setup();
  api.start.mockRejectedValueOnce(new DialerError());
  api.status.mockResolvedValueOnce({...prepared, media: "idle", activationId: null, ready: false});
  api.stop.mockResolvedValueOnce({...prepared, state: "ended", reason: "cancelled"});
  reservation.start();
  await vi.advanceTimersByTimeAsync(2000);
  expect(api.start).toHaveBeenCalledOnce();
  expect(api.stop).toHaveBeenCalledWith(attemptId, "cancelled", expect.any(AbortSignal));
  expect(events.terminal).toHaveBeenCalledExactlyOnceWith("unavailable");
});

test.each([["preview_in_progress", 409], ["stale_revision", 409], ["invalid_draft", 422], ["forbidden", 403]] as const)(
  "a definitive %s refusal never reissues or tries to claim another run", async (code, status) => {
    const {api, events, reservation} = setup();
    api.start.mockRejectedValueOnce(new DialerError(status, code));
    reservation.start();
    await vi.advanceTimersByTimeAsync(60_000);
    expect(api.start).toHaveBeenCalledOnce();
    expect(api.status).not.toHaveBeenCalled();
    expect(api.stop).not.toHaveBeenCalled();
    expect(events.terminal).toHaveBeenCalledExactlyOnceWith(status === 403 ? "revoked" : code);
    expect(vi.getTimerCount()).toBe(0);
  });

test("after a lost stop reply reconcile until the server confirms the reservation was released", async () => {
  const {api, events, reservation, active, stopped} = setup();
  reservation.start();
  await vi.advanceTimersByTimeAsync(1);
  api.stop.mockRejectedValueOnce(new DialerError());
  api.status.mockResolvedValueOnce({...active, state: "stopping", media: "stopping"})
    .mockResolvedValueOnce(stopped);
  reservation.stop("hangup");
  expect(events.ending).toHaveBeenCalledOnce();
  await vi.advanceTimersByTimeAsync(1);
  expect(events.terminal).not.toHaveBeenCalled();
  await vi.advanceTimersByTimeAsync(3000);
  expect(api.stop).toHaveBeenCalledOnce();
  expect(events.terminal).toHaveBeenCalledExactlyOnceWith("hangup");
  expect(vi.getTimerCount()).toBe(0);
});

test("reissue a lost stop only after status still reports the live run", async () => {
  const {api, events, reservation} = setup();
  reservation.start();
  await vi.advanceTimersByTimeAsync(1);
  api.stop.mockRejectedValueOnce(new DialerError());
  reservation.stop("hangup");
  await vi.advanceTimersByTimeAsync(2000);
  expect(api.stop).toHaveBeenCalledTimes(2);
  expect(api.status.mock.invocationCallOrder.at(-1)).toBeLessThan(api.stop.mock.invocationCallOrder[1]);
  expect(events.terminal).toHaveBeenCalledExactlyOnceWith("hangup");
});

test("renew at fifteen seconds but never extend the original hard deadline", async () => {
  const {api, events, reservation, active} = setup(21_000);
  api.status.mockResolvedValue({...active, expiresAt: Date.now() + 7_200_000});
  reservation.start();
  await vi.advanceTimersByTimeAsync(14_999);
  expect(api.renew).not.toHaveBeenCalled();
  await vi.advanceTimersByTimeAsync(2);
  expect(api.renew).toHaveBeenCalledOnce();
  await vi.advanceTimersByTimeAsync(6000);
  expect(events.terminal).toHaveBeenCalledExactlyOnceWith("expired");
  expect(reservation.usable()).toBe(false);
  expect(vi.getTimerCount()).toBe(0);
});

test("a missed renewal cannot revive a lease, even with a healthy peer", async () => {
  const {api, events, reservation} = setup();
  api.renew.mockRejectedValue(new DialerError(503));
  reservation.start();
  await vi.advanceTimersByTimeAsync(1);
  vi.setSystemTime(Date.now() + 46_000);
  expect(reservation.usable()).toBe(false);
  expect(events.ending).toHaveBeenCalledOnce();
  await vi.advanceTimersByTimeAsync(1000);
  expect(events.terminal).toHaveBeenCalledOnce();
  expect(api.renew).not.toHaveBeenCalled();
  expect(vi.getTimerCount()).toBe(0);
});

test("access loss during a renewal and a remote terminal update stop status polling", async () => {
  for (const reason of ["revoked", "remote_ended"]) {
    const {api, events, reservation, stopped} = setup();
    if (reason === "revoked") api.renew.mockRejectedValueOnce(new DialerError(403));
    else api.status.mockResolvedValueOnce({...stopped, reason});
    reservation.start();
    await vi.advanceTimersByTimeAsync(16_000);
    expect(events.terminal).toHaveBeenCalledExactlyOnceWith(reason);
    expect(vi.getTimerCount()).toBe(0);
  }
});

test("a response for another run cannot change connected controls", async () => {
  const {api, events, reservation, active} = setup();
  api.status.mockResolvedValueOnce({...active, runId: "another"});
  reservation.start();
  await vi.advanceTimersByTimeAsync(1000);
  expect(events.status).not.toHaveBeenCalled();
  expect(api.stop).toHaveBeenCalledOnce();
});

test("navigation cancels requests and asks the server to stop and discard", async () => {
  const {api, events, reservation} = setup();
  reservation.start();
  await vi.advanceTimersByTimeAsync(1);
  reservation.close("hangup");
  await vi.advanceTimersByTimeAsync(1000);
  expect(api.leave).toHaveBeenCalledExactlyOnceWith(attemptId, "hangup");
  expect(events.terminal).not.toHaveBeenCalled();
  expect(vi.getTimerCount()).toBe(0);
});

test("an online notification while start is in flight cannot cancel an uncommitted reservation", async () => {
  const {api, events, reservation, admitted} = setup();
  let resolve!: (run: Run) => void;
  api.start.mockImplementationOnce(() => new Promise(done => { resolve = done; }));
  reservation.start();
  reservation.refresh();
  await vi.advanceTimersByTimeAsync(500);
  expect(api.status).not.toHaveBeenCalled();
  resolve(admitted);
  await vi.advanceTimersByTimeAsync(1);
  expect(events.status).toHaveBeenCalledOnce();
  reservation.terminal("remote_ended");
  expect(vi.getTimerCount()).toBe(0);
});

test("a lost renewal response is reconciled from the server lease without another admission", async () => {
  const {api, events, reservation, active} = setup();
  api.renew.mockRejectedValue(new DialerError());
  api.status.mockImplementation(async () => ({ ...active, leaseUntil: Date.now() + 45_000 }));
  reservation.start();
  await vi.advanceTimersByTimeAsync(64_000);
  expect(reservation.usable()).toBe(true);
  expect(events.terminal).not.toHaveBeenCalled();
  expect(api.start).toHaveBeenCalledOnce();
  reservation.terminal("remote_ended");
  expect(vi.getTimerCount()).toBe(0);
});

test("an unresponsive owner cannot keep a stopping call alive forever", async () => {
  const {api, events, reservation} = setup();
  reservation.start();
  await vi.advanceTimersByTimeAsync(1);
  api.stop.mockRejectedValue(new DialerError());
  api.status.mockRejectedValue(new DialerError());
  reservation.stop("hangup");
  await vi.advanceTimersByTimeAsync(50_000);
  expect(events.terminal).toHaveBeenCalledExactlyOnceWith("hangup_unconfirmed");
  expect(vi.getTimerCount()).toBe(0);
  expect(api.renew).not.toHaveBeenCalled();
});

test("an unloading page cannot depend on a second fetch after a lost stop reply", async () => {
  const {api, reservation} = setup();
  reservation.start();
  await vi.advanceTimersByTimeAsync(1);
  api.leave.mockRejectedValueOnce(new DialerError());
  reservation.close("hangup");
  await vi.advanceTimersByTimeAsync(10);
  expect(api.leave).toHaveBeenCalledExactlyOnceWith(attemptId, "hangup");
  expect(api.stop).not.toHaveBeenCalled();
  expect(api.discard).not.toHaveBeenCalled();
});

test.each(["remote_ended", "limit"])("renew racing with %s preserves the confirmed ending", async reason => {
  const {api, reservation, events, stopped} = setup();
  api.renew.mockRejectedValueOnce(new DialerError(409, "lease_expired"));
  api.stop.mockResolvedValueOnce({...stopped, reason});
  reservation.start();
  await vi.advanceTimersByTimeAsync(15_001);
  expect(events.terminal).toHaveBeenCalledExactlyOnceWith(reason);
});

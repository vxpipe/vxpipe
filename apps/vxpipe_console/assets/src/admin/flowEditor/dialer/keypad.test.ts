import { afterEach, expect, test, vi } from "vitest";
import { dialerKeypad } from "./keypad";
import { DialerError, type DialerApi, type KeyResult } from "./api";
import { attemptId, runId } from "./testFixtures";

function setup() {
  vi.useFakeTimers();
  const api = {
    press: vi.fn<DialerApi["press"]>().mockResolvedValue({status: "applied"}),
    keyStatus: vi.fn<DialerApi["keyStatus"]>().mockResolvedValue({status: "applied"}),
  };
  const controller = new AbortController();
  const feedback = vi.fn();
  const denied = vi.fn();
  const keypad = dialerKeypad(api, attemptId, runId, controller.signal, feedback, denied);
  return {api, controller, keypad, feedback, denied};
}

afterEach(() => vi.useRealTimers());

test("presses serialize and each intentional repeat keeps its own activation and command ID", async () => {
  const { api, keypad, feedback } = setup();
  let confirm!: (result: KeyResult) => void;
  api.press.mockImplementationOnce(() => new Promise(resolve => { confirm = resolve; }));
  keypad.press("1", "menu-A");
  keypad.press("1", "menu-B");
  keypad.press("#", "menu-B");
  await vi.advanceTimersByTimeAsync(1);
  expect(api.press).toHaveBeenCalledOnce();
  confirm({status: "ignored", reason: "opening_playing"});
  await vi.advanceTimersByTimeAsync(1);
  expect(api.press.mock.calls.map(([id, command]) => [id, command.run_id, command.key, command.activation_id, command.sequence]))
    .toEqual([[attemptId, runId, "1", "menu-A", 1], [attemptId, runId, "1", "menu-B", 2], [attemptId, runId, "#", "menu-B", 3]]);
  expect(api.press.mock.calls[0][1].command_id).toMatch(/^1[.][0-9a-f-]{36}$/);
  expect(api.press.mock.calls[1][1].command_id).toMatch(/^2[.][0-9a-f-]{36}$/);
  expect(feedback).toHaveBeenLastCalledWith("Key # applied.");
});

test("a lost acknowledgement queries status without resending the press or blocking a new digit", async () => {
  const {api, keypad, feedback} = setup();
  api.press.mockRejectedValueOnce(new DialerError());
  api.keyStatus.mockRejectedValueOnce(new DialerError(404));
  keypad.press("6", "menu");
  await vi.advanceTimersByTimeAsync(5);
  expect(feedback).toHaveBeenCalledWith(expect.stringMatching(/unconfirmed/i));
  keypad.press("1", "menu");
  await vi.advanceTimersByTimeAsync(5000);
  expect(api.press).toHaveBeenCalledTimes(2);
  expect(api.keyStatus).toHaveBeenCalledWith(attemptId, api.press.mock.calls[0][1].command_id, expect.any(AbortSignal));
  expect(feedback).toHaveBeenLastCalledWith("Key 1 applied.");
});

test("a pending handoff can ultimately fail and never reports applied", async () => {
  const {api, keypad, feedback} = setup();
  api.press.mockResolvedValueOnce({status: "pending"});
  api.keyStatus.mockResolvedValueOnce({status: "pending"}).mockResolvedValueOnce({status: "failed", reason: "unavailable"});
  keypad.press("6", "menu");
  await vi.advanceTimersByTimeAsync(1);
  expect(feedback).toHaveBeenLastCalledWith(expect.stringMatching(/pending/i));
  await vi.advanceTimersByTimeAsync(5000);
  expect(feedback).toHaveBeenLastCalledWith("Key 6 failed.");
  expect(feedback).not.toHaveBeenCalledWith(expect.stringContaining("applied"));
  expect(api.press).toHaveBeenCalledOnce();
  expect(api.keyStatus).toHaveBeenCalledTimes(2);
});

test("an interrupted call drops queued presses instead of replaying them on resume", async () => {
  const {api, keypad, feedback} = setup();
  keypad.press("1", "menu");
  keypad.press("6", "menu");
  keypad.interrupt();
  await vi.advanceTimersByTimeAsync(1);
  api.press.mockResolvedValueOnce({status: "ignored", reason: "stale_activation"});
  keypad.press("*", "next");
  await vi.advanceTimersByTimeAsync(100);
  expect(api.press.mock.calls.map(([, command]) => command.key)).toEqual(["1", "*"]);
  expect(feedback).toHaveBeenLastCalledWith(expect.stringMatching(/menu changed/i));
});

test("unconfirmed keys remain uncertain when the ledger no longer has a result", async () => {
  const {api, keypad, feedback} = setup();
  api.press.mockResolvedValueOnce({status: "unconfirmed"});
  api.keyStatus.mockRejectedValue(new DialerError(404));
  keypad.press("7", "menu");
  await vi.advanceTimersByTimeAsync(90_000);
  expect(api.keyStatus.mock.calls.length).toBeGreaterThan(0);
  expect(api.keyStatus.mock.calls.length).toBeLessThan(6);
  expect(feedback).toHaveBeenLastCalledWith(expect.stringMatching(/unconfirmed/i));
  expect(api.press).toHaveBeenCalledOnce();
});

test("revoked access during receipt polling notifies the owner and teardown cancels all future work", async () => {
  const {api, keypad, controller, denied} = setup();
  api.press.mockResolvedValueOnce({status: "pending"});
  api.keyStatus.mockRejectedValueOnce(new DialerError(403));
  keypad.press("#", "menu");
  await vi.advanceTimersByTimeAsync(2000);
  expect(denied).toHaveBeenCalledOnce();
  controller.abort();
  keypad.press("6", "late");
  await vi.advanceTimersByTimeAsync(20_000);
  expect(api.keyStatus).toHaveBeenCalledOnce();
  expect(api.press).toHaveBeenCalledOnce();
  expect(vi.getTimerCount()).toBe(0);
});

test("an earlier unresolved key remains visible when a later press succeeds", async () => {
  const {api, keypad, feedback} = setup();
  api.press.mockRejectedValueOnce(new DialerError());
  api.keyStatus.mockRejectedValue(new DialerError(404));
  keypad.press("6", "menu");
  keypad.press("1", "menu");
  await vi.advanceTimersByTimeAsync(5000);
  expect(feedback).toHaveBeenLastCalledWith("Key 1 applied. Key 6 unconfirmed.");
  expect(api.press).toHaveBeenCalledTimes(2);
});

test.each(["pending", "alternating"])("receipt queries are bounded for a %s transfer with missing evidence", async mode => {
  const {api, keypad, feedback} = setup();
  api.press.mockResolvedValueOnce({status: "pending"});
  let index = 0;
  api.keyStatus.mockImplementation(async () => ({
    status: mode === "alternating" && ++index % 2 ? "unconfirmed" : "pending",
  }));
  keypad.press("6", "menu");
  await vi.advanceTimersByTimeAsync(3_600_000);
  expect(api.keyStatus.mock.calls.length).toBeLessThanOrEqual(16);
  expect(feedback).toHaveBeenLastCalledWith(expect.stringMatching(/unconfirmed/i));
  expect(vi.getTimerCount()).toBe(0);
  expect(api.press).toHaveBeenCalledOnce();
});

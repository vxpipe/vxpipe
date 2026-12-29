import { afterEach, expect, test, vi } from "vitest";
import type { EditorFetch } from "../editor-api";
import { dialerClient, DialerError, afterPermission } from "./api";
import { attemptId, runId, tabId, saved, preparation, connected, observation } from "./testFixtures";

const signal = new AbortController().signal;
afterEach(() => vi.useRealTimers());
function setup() {
  const fetch = vi.fn<EditorFetch>();
  return { fetch, client: dialerClient("sales east", "csrf", fetch)(tabId, saved) };
}

test("preparation and control use private POST bodies bound to one revision and tab", async () => {
  const { fetch, client } = setup();
  fetch.mockResolvedValueOnce(Response.json(preparation)).mockResolvedValueOnce(Response.json(connected));
  const checked = await client.prepare(signal);
  expect(checked).toMatchObject({ requestId: attemptId, binding: preparation.binding, callerNumber: null });
  expect(checked.expiresAt - Date.now()).toBeCloseTo(90_000, -3);
  const state = await client.status(checked.requestId, signal);
  expect(state).toMatchObject({ runId, mediaConfirmed: true, state: "active", media: "connected", activationId: "menu-a", ready: false });
  expect(state.expiresAt - Date.now()).toBeCloseTo(3_600_000, -3);
  expect(state.leaseUntil! - Date.now()).toBeCloseTo(45_000, -3);
  for (const [index, [path, init]] of fetch.mock.calls.entries()) {
    expect(path).toBe("/admin/api/tenants/sales%20east/flows/123/dialer/" + (index ? "status" : "prepare"));
    expect(init).toMatchObject({ credentials: "same-origin", method: "POST", cache: "no-store", redirect: "error",
      headers: { "content-type": "application/json", "x-csrf-token": "csrf" } });
    expect(JSON.parse(String(init?.body))).toEqual({ editor: tabId, revision: 3, ...(index ? { request_id: attemptId } : {}) });
  }
});

test("observation reads only the authorized full snapshot for the same run", async () => {
  const { fetch, client } = setup();
  fetch.mockResolvedValueOnce(Response.json(observation));
  const result = await client.observe(attemptId, runId, null, signal);
  expect(result).toMatchObject({ serverTime: Date.parse(observation.server_time), cursor: 1, revision: 1, usageIncomplete: false,
    snapshot: { call: { id: runId }, incarnation: {incarnationId: "incarnation"} } });
  expect(JSON.parse(String(fetch.mock.calls[0][1]?.body))).toEqual({ editor: tabId, revision: 3, request_id: attemptId, cursor: null });
  for (const invalid of [{run_id: "other"}, {server_time: "invalid"}, {cursor: -1}, {revision: 0},
    {snapshot: {...observation.snapshot, call: {...observation.snapshot.call, id: "other"}}}]) {
    fetch.mockResolvedValueOnce(Response.json({...observation, ...invalid}));
    await expect(client.observe(attemptId, runId, 1, signal)).rejects.toBeInstanceOf(DialerError);
  }
});

test("a control acknowledgement must match the attempt and saved revision", async () => {
  const { fetch, client } = setup();
  for (const invalid of [{request_id: tabId}, {media_confirmed: "yes"}, {revision: 2}, {lease_until: "invalid"}, {activation_id: null}, {media: "invalid"}]) {
    fetch.mockResolvedValueOnce(Response.json({...connected, ...invalid}));
    await expect(client.status(attemptId, signal)).rejects.toBeInstanceOf(DialerError);
  }
  fetch.mockResolvedValueOnce(Response.json({...preparation, binding: null}));
  await expect(client.prepare(signal)).rejects.toBeInstanceOf(DialerError);
});

test("only typed errors survive an error page or permission loss", async () => {
  const { fetch, client } = setup();
  fetch.mockResolvedValueOnce(Response.json({error: {code: "preview_in_progress", retry_after_seconds: 10, reason: "private"}}, {status: 409}))
    .mockResolvedValueOnce(new Response("private", {status: 403}))
    .mockResolvedValueOnce(new Response("private", {status: 200}));
  await expect(client.start(attemptId, signal)).rejects.toMatchObject({status: 409, code: "preview_in_progress", retryAfter: 10});
  await expect(client.prepare(signal)).rejects.toMatchObject({status: 403});
  await expect(client.start(attemptId, signal)).rejects.toMatchObject({code: "unavailable"});
  expect(fetch).toHaveBeenCalledTimes(3);
});

test("stop and discard can outlive a page, with no credential or run ID in the URL", async () => {
  const { fetch, client } = setup();
  fetch.mockResolvedValueOnce(Response.json({...connected, state: "stopping"})).mockResolvedValueOnce(Response.json({discarded: true}));
  await client.stop(attemptId, "cancelled");
  await client.discard(attemptId);
  for (const [url, init] of fetch.mock.calls) {
    expect(init?.keepalive).toBe(true);
    expect(String(url)).not.toContain(attemptId);
    expect(JSON.parse(String(init?.body)).request_id).toBe(attemptId);
  }
});

test("each key press times out independently without replay", async () => {
  vi.useFakeTimers();
  const { fetch, client } = setup();
  fetch.mockImplementation((_, init) => new Promise((_, reject) => {
    init!.signal!.addEventListener("abort", () => reject(new DOMException("Aborted", "AbortError")));
  }));
  const acknowledgement = client.press(attemptId, {run_id: runId, command_id: "1." + tabId, sequence: 1, activation_id: "a", key: "*"}, signal);
  const rejection = expect(acknowledgement).rejects.toBeInstanceOf(DialerError);
  await vi.advanceTimersByTimeAsync(2000);
  await rejection;
  expect(fetch).toHaveBeenCalledOnce();
});

test("an unanswered microphone prompt can outlive a preparation but never changes the approved binding", async () => {
  vi.useFakeTimers();
  const { fetch, client } = setup();
  fetch.mockResolvedValueOnce(Response.json(preparation))
    .mockResolvedValueOnce(Response.json({...preparation, request_id: tabId}))
    .mockResolvedValueOnce(Response.json({...preparation, binding: "changed"}));
  const first = await client.prepare(signal);
  expect(await afterPermission(client, first, signal)).toBe(first);
  expect(fetch).toHaveBeenCalledOnce();
  await vi.advanceTimersByTimeAsync(91_000);
  const recent = await afterPermission(client, first, signal);
  expect(recent.requestId).toBe(tabId);
  await vi.advanceTimersByTimeAsync(91_000);
  await expect(afterPermission(client, recent, signal)).rejects.toMatchObject({code: "stale_bindings"});
  expect(fetch).toHaveBeenCalledTimes(3);
  expect(fetch.mock.calls.every(([url]) => String(url).endsWith("/prepare"))).toBe(true);
});

test("cancelled permission cannot refresh or reuse an attempt", async () => {
  const { fetch, client } = setup();
  fetch.mockResolvedValueOnce(Response.json(preparation));
  const first = await client.prepare(signal);
  const cancelled = new AbortController();
  cancelled.abort();
  await expect(afterPermission(client, first, cancelled.signal)).rejects.toThrow();
  expect(fetch).toHaveBeenCalledOnce();
});

test("departure is one atomic keepalive request, including if its response is lost", async () => {
  const {fetch, client} = setup();
  fetch.mockRejectedValueOnce(new TypeError());
  await expect(client.leave(attemptId, "cancelled")).rejects.toBeInstanceOf(DialerError);
  expect(fetch).toHaveBeenCalledOnce();
  const [path, init] = fetch.mock.calls[0];
  expect(path).toBe("/admin/api/tenants/sales%20east/flows/123/dialer/leave");
  expect(init?.keepalive).toBe(true);
  expect(JSON.parse(String(init?.body))).toEqual({ editor: tabId, revision: 3, request_id: attemptId, reason: "cancelled" });
});

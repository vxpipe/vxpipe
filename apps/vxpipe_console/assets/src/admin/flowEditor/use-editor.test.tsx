import { act, renderHook, waitFor } from "@testing-library/react";
import { expect, test, vi } from "vitest";
import { editorFixture } from "./editorFixtures";
import type { EditorResult, EditorSnapshot } from "./editor-state";
import { useEditor, type ExecuteEditorRequest } from "./use-editor";

const snapshot: EditorSnapshot = { document: structuredClone(editorFixture), saved: { flowId: "appointments", revision: 3, publishedRevision: null } };
snapshot.document.source.defaults = {
  model_type: "llm",
  capabilities: {
    llm: { provider: "google", model: "gemini-2.5-flash" },
    text_to_speech: { provider: "morse_code", model: "morse" },
    speech_to_text: { provider: "morse_code", model: "morse" },
  },
};
function deferred() {
  let resolve!: (value: EditorResult) => void;
  const promise = new Promise<EditorResult>((done) => { resolve = done; });
  return { promise, resolve };
}

test("duplicate clicks send one exact snapshot and completion preserves newer edits", async () => {
  const request = deferred();
  const execute = vi.fn(() => request.promise);
  const { result } = renderHook(() => useEditor(snapshot, execute));
  act(() => { result.current.save(); result.current.save(); });
  expect(execute).toHaveBeenCalledTimes(1);
  expect(execute.mock.calls[0]).toEqual([{ id: 1, action: "save", source: snapshot.document.source, flowId: "appointments", revision: 3 }, expect.any(AbortSignal)]);
  act(() => result.current.edit({ ...snapshot.document, source: { ...snapshot.document.source, name: "New edit" } }));
  await act(async () => request.resolve({ status: 201, revision: 4 }));
  expect(result.current.state.document.source.name).toBe("New edit");
  expect(result.current.state.saved?.revision).toBe(4);
  expect(result.current.dirty).toBe(true);
});

test("client-blocked actions never reach the transport", () => {
  const execute = vi.fn();
  const { result } = renderHook(() => useEditor(snapshot, execute));
  act(() => result.current.edit({ ...snapshot.document, source: { ...snapshot.document.source, name: "x".repeat(257) } }));
  act(() => result.current.save());
  expect(execute).not.toHaveBeenCalled();
  expect(result.current.state.feedback.toast?.message).toBe("Fix 1 issue before saving");
});

test.each(["throw", "reject"])("a transport %s keeps edits and retry uses the latest draft", async (failure) => {
  const execute = vi.fn((): Promise<EditorResult> => {
    if (failure === "throw") throw new Error("Transport unavailable");
    return Promise.reject(new Error("Transport unavailable"));
  });
  const { result } = renderHook(() => useEditor(snapshot, execute));
  act(() => result.current.save());
  await waitFor(() => expect(result.current.state.feedback.toast?.action).toBe("retry"));
  execute.mockResolvedValue({ status: 201, revision: 4 });
  act(() => result.current.edit({ ...snapshot.document, source: { ...snapshot.document.source, name: "Retry this" } }));
  await act(async () => result.current.retry());
  expect(execute).toHaveBeenCalledTimes(2);
  expect(execute).toHaveBeenLastCalledWith(expect.objectContaining({ source: expect.objectContaining({ name: "Retry this" }) }), expect.any(AbortSignal));
  expect(result.current.dirty).toBe(false);
});

test("reload aborts pending work and ignores its late success", async () => {
  const request = deferred();
  const execute = vi.fn<ExecuteEditorRequest>(() => request.promise);
  const { result } = renderHook(() => useEditor(snapshot, execute));
  act(() => result.current.save());
  const signal = execute.mock.calls[0]![1];
  act(() => result.current.load({ ...snapshot, saved: { ...snapshot.saved!, revision: 8 } }));
  expect(signal.aborted).toBe(true);
  await act(async () => request.resolve({ status: 201, revision: 4 }));
  expect(result.current.state.saved?.revision).toBe(8);
  expect(result.current.state.feedback.toast).toBeNull();
});

test("unmount aborts a publish save; late success cannot publish or redirect", async () => {
  const request = deferred();
  const execute = vi.fn<ExecuteEditorRequest>(() => request.promise);
  const expired = vi.fn();
  const { result, unmount } = renderHook(() => useEditor({ document: snapshot.document }, execute, expired));
  act(() => result.current.publish());
  unmount();
  expect(execute.mock.calls[0]![1].aborted).toBe(true);
  await act(async () => request.resolve({ status: 201, flowId: "created", revision: 1 }));
  expect(expired).not.toHaveBeenCalled();
  expect(execute).toHaveBeenCalledTimes(1);
});

test("session expiry notifies the host once and keeps the draft available", async () => {
  const execute = vi.fn(async () => ({ status: 401 }));
  const expired = vi.fn();
  const { result } = renderHook(() => useEditor(snapshot, execute, expired));
  act(() => result.current.edit({ ...snapshot.document, source: { ...snapshot.document.source, name: "Retain me" } }));
  await act(async () => result.current.save());
  act(() => result.current.save());
  expect(expired).toHaveBeenCalledTimes(1);
  expect(execute).toHaveBeenCalledTimes(1);
  expect(result.current.state.document.source.name).toBe("Retain me");
});

test("invalid-request defects are logged without source or backend reason text", async () => {
  const log = vi.spyOn(console, "error").mockImplementation(() => {});
  try {
    const execute = vi.fn(async () => ({ status: 400, error: { code: "invalid_request", reason: "Do not log backend payloads" } }));
    const { result } = renderHook(() => useEditor(snapshot, execute));
    await act(async () => result.current.save());
    expect(log).toHaveBeenCalledExactlyOnceWith("Flow editor sent an invalid request.", { action: "save" });
  } finally { log.mockRestore(); }
});

test("Publish saves the clicked draft then publishes its returned revision, preserving subsequent edits", async () => {
  const save = deferred();
  const execute = vi.fn<ExecuteEditorRequest>().mockImplementationOnce(() => save.promise).mockResolvedValueOnce({ status: 200, revision: 4 });
  const { result } = renderHook(() => useEditor(snapshot, execute));
  act(() => result.current.edit({ ...snapshot.document, source: { ...snapshot.document.source, defaults: { model_type: "llm", capabilities: { ...snapshot.document.source.defaults?.capabilities, text_to_speech: { provider: "elevenlabs", model: "eleven_flash_v2_5", credential_name: "elevenlabs", options: { voice: "JBFqnCBsd6RMkjVDRZzb" } } } }, participants: { ...snapshot.document.source.participants, __entry__: { type: "entry", opening: { type: "text", text: "Welcome." } } } } }));
  act(() => { result.current.publish(); result.current.publish(); });
  expect(execute).toHaveBeenCalledTimes(1);
  expect(execute.mock.calls[0]![0]).toMatchObject({ action: "save", source: { participants: { __entry__: { opening: { text: "Welcome." } } } } });
  act(() => result.current.edit({ ...result.current.state.document, source: { ...result.current.state.document.source, name: "Next draft" } }));
  await act(async () => save.resolve({ status: 201, revision: 4 }));
  await waitFor(() => expect(result.current.state.saved?.publishedRevision).toBe(4));
  expect(execute.mock.calls[1]![0]).toMatchObject({ action: "publish", flowId: "appointments", revision: 4, source: { name: snapshot.document.source.name } });
  expect(result.current.state.document.source.name).toBe("Next draft");
  expect(result.current.dirty).toBe(true);
});

test.each([{}, { status: 422 }, { status: 201 }])("failed or malformed save never advances to publication: %j", async failure => {
  const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValue(failure);
  const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
  await act(async () => result.current.publish());
  expect(execute).toHaveBeenCalledTimes(1);
  expect(result.current.state.saved).toBeUndefined();
  expect(result.current.dirty).toBe(true);
});

test("Publish on a new flow uses its assigned server identity", async () => {
  const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValueOnce({ status: 201, flowId: "created", revision: 1 }).mockResolvedValueOnce({ status: 200, flowId: "created", revision: 1 });
  const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
  await act(async () => result.current.publish());
  expect(execute.mock.calls.map(([request]) => request.action)).toEqual(["save", "publish"]);
  expect(result.current.state.saved).toEqual({ flowId: "created", revision: 1, publishedRevision: 1 });
});

test("a spoken Entry opening with speech-to-speech defaults and a call voice saves and publishes", async () => {
  const conflict = structuredClone(snapshot);
  conflict.document.source.defaults = {
    model_type: "speech_to_speech",
    capabilities: {
      speech_to_speech: { provider: "google", model: "voice" },
      text_to_speech: { provider: "morse_code", model: "morse" },
      speech_to_text: { provider: "morse_code", model: "morse" },
    },
  };
  conflict.document.source.participants.__entry__ = { type: "entry", opening: { type: "text", text: "Welcome" } };
  const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValue({status: 201, revision: 4});
  const {result} = renderHook(() => useEditor(conflict, execute));
  await act(async () => result.current.save());
  expect(execute).toHaveBeenCalledTimes(1);
  expect(execute.mock.calls[0]![0].source.participants.__entry__?.opening).toEqual({ type: "text", text: "Welcome" });
  expect(result.current.state.clientIssues.filter((i) => JSON.stringify(i.path) === JSON.stringify(["participants", "__entry__", "opening"]))).toEqual([]);
});

test.each([{}, {status: 201}, {status: 503}])("an ambiguous creation retries only the first snapshot before saving newer changes %j", async failure => {
  const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValueOnce(failure)
    .mockResolvedValueOnce({ status: 201, flowId: "42", revision: 1 })
    .mockResolvedValueOnce({ status: 201, flowId: "42", revision: 2 });
  const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
  await act(async () => result.current.publish());
  expect(result.current.dirty).toBe(true);
  act(() => result.current.edit({ ...snapshot.document, source: { ...snapshot.document.source, name: "Latest edit" } }));
  await act(async () => result.current.save());
  const requests = execute.mock.calls.map(([request]) => request);
  expect(requests.map(request => request.action)).toEqual(["save", "save", "save"]);
  expect(requests[0].creationId).toMatch(/^[a-f0-9-]{36}$/);
  expect(requests[1].creationId).toBe(requests[0].creationId);
  expect(requests[1].source).toEqual(requests[0].source);
  expect(requests[2]).toMatchObject({flowId: "42", revision: 1, source: {name: "Latest edit"}});
  expect(requests[2].creationId).toBeUndefined();
  expect(result.current.state.saved).toEqual({flowId: "42", revision: 2, publishedRevision: null});
  expect(result.current.dirty).toBe(false);
});

test("a first-save retry with no new edits does not append another revision", async () => {
  const execute = vi.fn<ExecuteEditorRequest>().mockRejectedValueOnce(new TypeError())
    .mockResolvedValueOnce({status: 201, revision: 1, flowId: "42"});
  const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
  await act(async () => result.current.save());
  await act(async () => result.current.save());
  expect(execute).toHaveBeenCalledTimes(2);
  const [first, retry] = execute.mock.calls.map(([request]) => request);
  expect(first.creationId).toBeTruthy();
  expect(retry.creationId).toBe(first.creationId);
  expect(result.current.dirty).toBe(false);
});

test("a new edit during first-save recovery stays dirty and suppresses publication", async () => {
  const recovery = deferred();
  const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValueOnce({}).mockImplementation(() => recovery.promise);
  const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
  await act(async () => result.current.save());
  act(() => result.current.publish());
  act(() => result.current.edit({ ...snapshot.document, source: { ...snapshot.document.source, name: "Unsubmitted" } }));
  await act(async () => recovery.resolve({status: 201, revision: 1, flowId: "42"}));
  expect(execute).toHaveBeenCalledTimes(2);
  expect(result.current.state.document.source.name).toBe("Unsubmitted");
  expect(result.current.dirty).toBe(true);
});

test("first saves still work when randomUUID needs a secure browser context", async () => {
  const values = globalThis.crypto.getRandomValues.bind(globalThis.crypto);
  vi.stubGlobal("crypto", { getRandomValues: values });
  try {
    const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValue({status: 201, revision: 1, flowId: "42"});
    const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
    await act(async () => result.current.save());
    expect(execute).toHaveBeenCalledOnce();
    expect(execute.mock.calls[0][0].creationId).toMatch(/^[a-f0-9-]{14}4[a-f0-9-]{3}-[89ab][a-f0-9-]{16}$/);
  } finally { vi.unstubAllGlobals(); }
});

test("recovery keeps participant renames and publishes the newly saved revision only on request", async () => {
  const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValueOnce({})
    .mockResolvedValueOnce({ status: 201, flowId: "42", revision: 1 })
    .mockResolvedValueOnce({ status: 201, flowId: "42", revision: 2 })
    .mockResolvedValueOnce({ status: 200, flowId: "42", revision: 2 });
  const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
  await act(async () => result.current.save());
  const { renameParticipant } = await import("./participants");
  const old = "intake";
  const edited = renameParticipant(snapshot.document, old, "support");
  act(() => result.current.edit(edited, { previous: old, next: "support" }));
  await act(async () => result.current.publish());
  expect(execute.mock.calls.map(([request]) => request.action)).toEqual(["save", "save", "save", "publish"]);
  expect(execute.mock.calls[2][0].participantRenames).toEqual({[old]: "support"});
  expect(execute.mock.calls[3][0].revision).toBe(2);
});

test("Retry after editing a failed Publish only saves the new draft", async () => {
  const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValueOnce({})
    .mockResolvedValueOnce({ status: 201, flowId: "42", revision: 1 })
    .mockResolvedValue({ status: 201, flowId: "42", revision: 2 });
  const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
  await act(async () => result.current.publish());
  act(() => result.current.edit({ ...snapshot.document, source: { ...snapshot.document.source, name: "Latest edit" } }));
  expect(result.current.state.feedback.toast?.action).toBe("retry");
  await act(async () => result.current.retry());
  expect(execute.mock.calls.map(([request]) => request.action)).toEqual(["save", "save", "save"]);
  expect(result.current.state.saved?.publishedRevision).toBeNull();
  expect(result.current.dirty).toBe(false);
});

test("Retry without intervening edits can still publish the recovered draft", async () => {
  const execute = vi.fn<ExecuteEditorRequest>().mockResolvedValueOnce({})
    .mockResolvedValue({ status: 201, flowId: "42", revision: 1 });
  const { result } = renderHook(() => useEditor({ document: snapshot.document }, execute));
  await act(async () => result.current.publish());
  await act(async () => result.current.retry());
  expect(execute.mock.calls.map(([request]) => request.action)).toEqual(["save", "save", "publish"]);
  expect(result.current.state.saved?.publishedRevision).toBe(1);
});

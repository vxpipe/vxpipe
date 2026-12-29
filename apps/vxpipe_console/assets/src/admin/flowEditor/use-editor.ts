import { useCallback, useEffect, useRef, useState } from "react";
import { createEditorState, editorReducer, isDirty, type EditorEvent, type EditorRequest, type EditorResult, type EditorSnapshot } from "./editor-state";
import type { SourceDocument } from "./types";
import type { ActionFeedback } from "./errorPresentation";
import type { ModelCatalog } from "../modelCatalog";
import { voiceSelectionIssues } from "./voice-validation";

export type ExecuteEditorRequest = (request: EditorRequest, signal: AbortSignal) => Promise<EditorResult>;

// Transport is injected so the complete editor can run in Storybook before API wiring.
export function useEditor(snapshot: EditorSnapshot, execute: ExecuteEditorRequest, onSessionExpired?: () => void, catalog?: ModelCatalog) {
  const [state, setState] = useState(() => createEditorState(snapshot));
  const current = useRef(state);
  const mounted = useRef(true);
  const creationId = useRef<string | undefined>(undefined);
  const active = useRef<AbortController | undefined>(undefined);
  const lastAction = useRef<{ action: EditorRequest["action"]; version: number } | undefined>(undefined);

  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; active.current?.abort(); };
  }, []);

  const dispatch = useCallback((event: EditorEvent) => {
    // Keep event handlers synchronous: two clicks in one render cannot start two writes.
    const next = editorReducer(current.current, event, catalog);
    current.current = next;
    setState(next);
    return next;
  }, [catalog]);

  const start = useCallback((action: EditorRequest["action"]) => {
    if (!mounted.current || current.current.pending) return;
    const next = dispatch({ type: "start", action });
    let request = next.pending;
    if (!request) return;
    lastAction.current = { action, version: next.editVersion };
    const controller = new AbortController();
    active.current = controller;
    const run = async () => {
      while (request) {
        let result: EditorResult;
        try {
          if (request.action === "save" && !request.flowId) {
            creationId.current ??= newCreationId();
            result = await execute({ ...request, creationId: creationId.current }, controller.signal);
          } else {
            result = await execute(request, controller.signal);
          }
        }
        catch { result = {}; }
        if (!mounted.current || controller.signal.aborted || current.current.pending?.id !== request.id) return;
        if (result.status === 400 && result.error?.code === "invalid_request") console.error("Flow editor sent an invalid request.", { action: request.action });
        const expired = current.current.feedback.sessionExpired;
        const completed = dispatch({ type: "complete", id: request.id, result });
        if (!expired && completed.feedback.sessionExpired) onSessionExpired?.();
        request = completed.pending;
      }
      active.current = undefined;
    };
    void run();
  }, [dispatch, execute, onSessionExpired]);

  const edit = useCallback((document: SourceDocument, rename?: { previous: string; next: string }) => { dispatch({ type: "edit", document, ...(rename ? { rename } : {}) }); }, [dispatch]);
  const save = useCallback(() => start("save"), [start]);
  const publish = useCallback(() => start("publish"), [start]);
  const retry = useCallback(() => {
    const last = lastAction.current;
    if (last && current.current.feedback.toast?.action === "retry") {
      // Retrying a failed write preserves edits. Only the clicked version has permission to publish.
      start(last.version === current.current.editVersion ? last.action : "save");
    }
  }, [start]);
  const load = useCallback((next: EditorSnapshot) => {
    active.current?.abort();
    active.current = undefined;
    lastAction.current = undefined;
    creationId.current = undefined;
    dispatch({ type: "load", snapshot: next });
  }, [dispatch]);
  const dismissToast = useCallback(() => { dispatch({ type: "dismiss-toast" }); }, [dispatch]);
  const reportFeedback = useCallback((feedback: ActionFeedback) => { dispatch({ type: "feedback", feedback }); }, [dispatch]);
  const issues = catalog ? [...state.clientIssues, ...voiceSelectionIssues(state.document.source, catalog)] : state.clientIssues;
  return { state, issues, dirty: isDirty(state), edit, save, publish, retry, load, dismissToast, reportFeedback };
}

// Flow authoring also works on local HTTP origins where randomUUID may be absent.
function newCreationId() {
  if (typeof crypto.randomUUID === "function") return crypto.randomUUID();
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  const hex = Array.from(bytes, byte => byte.toString(16).padStart(2, "0")).join("");
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join("-");
}

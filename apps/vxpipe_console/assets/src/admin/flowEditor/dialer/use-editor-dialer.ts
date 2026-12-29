import { useEffect, useMemo, useSyncExternalStore } from "react";
import type { EditorFetch } from "../editor-api";
import { dialerClient } from "./api";
import { dialerSession } from "./session";

export function useEditorDialer(editorKey: string | undefined, tenantKey: string, csrf: string, fetch: EditorFetch) {
  // The key changes when another draft loads. The initial /new replacement
  // intentionally keeps it, along with the microphone and the in-flight call.
  const session = useMemo(() => editorKey ? dialerSession(dialerClient(tenantKey, csrf, fetch)) : undefined,
    [editorKey, tenantKey, csrf, fetch]);
  useEffect(() => {
    if (!session) return;
    function resume() { if (document.visibilityState === "visible") session?.refresh(); }
    window.addEventListener("pagehide", session.leave);
    window.addEventListener("online", session.refresh);
    document.addEventListener("visibilitychange", resume);
    return () => {
      window.removeEventListener("pagehide", session.leave);
      window.removeEventListener("online", session.refresh);
      document.removeEventListener("visibilitychange", resume);
      session.leave();
    };
  }, [session]);

  // Keep the route out of transcript updates. Only guard transitions need
  // to re-render the editor and its navigation dialog.
  const testing = useSyncExternalStore(session?.subscribe ?? inactive, () => {
    const phase = session?.getSnapshot().phase;
    return !!phase && phase !== "ready" && phase !== "ended";
  });
  return {session, testing};
}

const inactive = () => () => {};

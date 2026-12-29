import { useEffect, useSyncExternalStore } from "react";
import { FlowDialer } from "../FlowDialer";
import type { EditorWorkspace } from "../flow-editor";
import { previewCaller, restriction } from "./caller";
import type { dialerSession } from "./session";
import { denied } from "./messages";

type Props = EditorWorkspace & {
  session: ReturnType<typeof dialerSession>;
  canEdit: boolean;
  theme: "light" | "dark";
};

export function DialerWorkspace({session, draft, source, renderEditor, theme, canEdit}: Props) {
  const state = useSyncExternalStore(session.subscribe, session.getSnapshot);
  const title = source.name || "New flow";
  const allowed = canEdit && !draft.readOnly;
  useEffect(() => {
    if (!allowed) session.revoke();
  }, [session, allowed]);
  const timeZone = draft.saved?.publication?.timezone ?? "UTC";

  return <FlowDialer {...state} theme={theme} initialMode="editor"
    draft={draft} renderEditor={renderEditor} flowName={state.flowName ?? title}
    caller={state.caller ?? previewCaller(source)}
    blocked={allowed ? state.blocked ?? restriction(source) : denied}
    inspection={allowed && state.inspection ? {...state.inspection, timeZone} : undefined}
    onEdit={session.edit} onStart={() => { if (allowed && draft.saved) session.start(draft.saved, title); }}
    onStop={session.stop} onPress={session.press} onMicrophone={session.mute} onSpeaker={session.speaker} />;
}

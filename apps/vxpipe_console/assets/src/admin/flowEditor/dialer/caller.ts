import type { DialerCaller } from "../FlowDialer";
import type { FlowSource } from "../types";
import { outgoing, webStaff } from "./messages";

const phoneCaller = { kind: "phone", phoneNumber: "+1234567890" } as const;
const webCaller = { kind: "webrtc" } as const;

export function previewCaller(source?: FlowSource): DialerCaller | undefined {
  const id = source?.incoming_call?.caller ?? source?.entry_caller;
  const participant = id && source?.participants[id];
  if (!participant || participant.type !== "human" || participant.connection.mode !== "receive") return;
  return participant.connection.service === "web" ? webCaller : phoneCaller;
}

// Local guidance only. The server validates the saved graph, including
// browser staff reachable through transfers, before asking for the mic.
export function restriction(draft: FlowSource) {
  if (draft.outgoing_call) return outgoing;
  const handler = draft.incoming_call && draft.participants[draft.incoming_call.handled_by];
  if (handler?.type === "human" && handler.connection.service === "web") return webStaff;
  return previewCaller(draft) ? undefined : "Choose an incoming connection in the editor.";
}

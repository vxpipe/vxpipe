import { useEffect, useRef, useState } from "react";
import { createCallDetailsStore, type ActivityEvent, type CallDetailsSnapshot, type CallDetailsTimelineEntity } from "@vxpipe/core";
import { callDetailsFixture } from "../callDetailsFixtures";
import type { DialerCaller, DialerPhase, DialerProps } from "./FlowDialer";
import type { KeypadKey } from "./keypad-actions";
import type { FlowSource, SourceDocument } from "./types";
import { pageSnapshot } from "./page-fixtures";

export type DialerScenario = Exclude<DialerPhase, "requesting"> | "editor" | "previous" | "denied" | "microphone" | "reconnecting" | "unconfirmed" | "unsupported"
  | "loading" | "staff" | "playback" | "occupied" | "device" | "expired" | "conflict" | "interrupted" | "incomplete";
export type MicrophoneResponse = "Waiting" | "Allow" | "Block";
const microphoneBlocked = "Microphone blocked. Allow microphone access in your browser, then try again.";

const initialErrors: Partial<Record<DialerScenario, string>> = {
  microphone: microphoneBlocked,
  device: "No microphone found. Check that it’s connected and try again.",
  occupied: "You already have a test call in this workspace. End it before starting another.",
  expired: "Your previous test call has expired. Start a new call to test this draft.",
};
const restrictions: Partial<Record<DialerScenario, string>> = {
  denied: "You need edit access to test this flow.",
  conflict: "Someone saved a newer revision. Review the changes in the editor before trying again.",
};

export function dialerExample(scenario: DialerScenario, service: "web" | "telnyx" = "telnyx") {
  if (scenario === "unsupported") return pageSnapshot("outgoing").document;
  const document = dialerDocument(service);
  if (scenario === "staff") {
    document.source.participants.desk = {
      type: "human", connection: { service: "web", mode: "receive", admission: "start_call" },
    };
    document.source.incoming_call!.handled_by = "desk";
  }
  return document;
}

const phoneCaller = { kind: "phone", phoneNumber: "+1234567890" } as const;
const webCaller = { kind: "webrtc" } as const;

function previewCaller(source?: FlowSource): DialerCaller | undefined {
  const id = source?.incoming_call?.caller ?? source?.entry_caller;
  const participant = id && source?.participants[id];
  if (!participant || participant.type !== "human" || participant.connection.mode !== "receive") return;
  return participant.connection.service === "web" ? webCaller : phoneCaller;
}

export function dialerDocument(service: "web" | "telnyx" = "telnyx"): SourceDocument {
  const { source } = pageSnapshot("default").document;
  source.name = "Appointment reception";
  source.participants = {
    caller: service === "web" ? source.participants.caller : {
      type: "human", connection: { service, mode: "receive", admission: "start_call", number: "+15550001000" },
    },
    intake: {
      type: "agent", name: "Reception", prompt: "Welcome the caller to reception. Offer a callback on key 1 or a transfer to billing on key 6. Confirm any callback request.",
      transfers: ["billing"], variable_permissions: { caller: ["read"], appointment: ["read", "write"] },
      keypad_actions: { caller: {
        "1": { type: "variable", section: "appointment", path: ["callback_requested"] },
        "6": { type: "transfer", participant: "billing" },
      } },
    },
    billing: { type: "agent", name: "Billing", prompt: "Help the caller with invoice questions. Ask for the date of the appointment and confirm what they would like to know." },
  };
  source.call_variables = { sections: {
    caller: { schema: { type: "object", properties: { phone_number: { type: "string" } } } },
    appointment: { schema: { type: "object", properties: { callback_requested: { type: "boolean" } } } },
  } };
  return { source, readOnly: false };
}

const start = Date.UTC(2026, 11, 29, 10, 4);
const at = (seconds: number) => new Date(start + seconds * 1000).toISOString();

function message(id: string, seconds: number, participantId: string, text: string, streaming = false): CallDetailsTimelineEntity {
  return { id, revision: 1, kind: "message", value: { id, participantId, text, occurredAt: at(seconds), state: streaming ? "streaming" : "final" } };
}

function event(seconds: number, data: Omit<ActivityEvent, "occurredAt">): CallDetailsTimelineEntity {
  return { id: data.id, revision: 1, kind: "activity", value: { ...data, occurredAt: at(seconds) } };
}

function ongoingSnapshot() {
  const base = callDetailsFixture("ongoing");
  if (base.status !== "ready") throw new Error("Missing ongoing fixture");
  return base.controller.details.getSnapshot();
}

type SamplePress = { digit: KeypadKey; second: number; menuChanged?: boolean };

function sample(original: CallDetailsSnapshot, callId: string, connection: DialerCaller, elapsed: number, presses: SamplePress[], ended: boolean): CallDetailsSnapshot {
  const timeline = [
    event(0, { id: "connected", kind: "call", text: "Call connected" }),
    message("opening", 0, "intake", "Welcome to reception. For a callback, press 1. For billing, press 6.", !ended && elapsed < 3),
  ];
  let billing = false;
  let setter: string | undefined;
  presses.forEach(({ digit, second, menuChanged }, index) => {
    const eventId = "press-" + index;
    const trigger = { type: "dtmf", eventId, key: digit, pressedBy: "caller" } as const;
    const callback = !billing && digit === "1";
    const transfer = !billing && digit === "6";
    timeline.push(event(second, {
      kind: "call", id: eventId, text: "Keypad press " + digit, eventKind: "keypad_pressed",
      keypad: { ...trigger, outcome: callback ? { status: "applied", action: "Set appointment.callback_requested = true" }
        : transfer ? { status: "applied", action: "Transfer to Billing" } : { status: "ignored", reason: menuChanged ? "stale_activation" : "no_matching_action" } },
    }));
    if (callback) {
      setter = eventId;
      timeline.push(message(eventId + "-response", second, "intake", "I’ve requested a callback. Press 6 if you’d also like to speak to billing."));
    }
    if (transfer) {
      billing = true;
      timeline.push(event(second, { kind: "transfer", eventKind: "participant_transfer_completed", id: "transfer", text: "Transfer to Billing · completed", trigger }),
        message("billing", second, "billing", "You’re through to billing. How can I help?", !ended && elapsed - second < 3));
    }
  });
  if (ended) timeline.push(event(elapsed, { kind: "call", id: "ended", text: "Caller hung up" }));
  const [caller, agent] = original.participants;
  return {
    ...original, audioQualityUnavailable: true,
    call: { ...original.call, id: callId, createdAt: at(0), startedAt: at(0), endedAt: ended ? at(elapsed) : null,
      state: ended ? "ended" : "running", durationMs: elapsed * 1000, terminalReason: ended ? "caller_hangup" : null },
    incarnation: { roomId: "room-" + callId, incarnationId: "run-" + callId },
    participants: [
      { ...caller, value: { ...caller.value, state: ended ? "left" : "listening", connection } },
      { ...agent, id: "intake", value: { ...agent.value, id: "intake", name: "Reception", tools: [], systemPrompt: null,
        transferPolicies: [{name: "Billing", description: "Invoice questions"}], state: ended || billing ? "left" : "listening" } },
      { ...agent, id: "billing", value: { ...agent.value, id: "billing", name: "Billing", tools: [], systemPrompt: null,
        transferPolicies: [], state: !billing ? "inactive" : ended ? "left" : "listening" } },
    ],
    metrics: [{ ...original.metrics[0], value: { ...original.metrics[0].value, value: elapsed * 1000 } }],
    timeline: timeline.map((item, index) => ({ ...item, sourceSequence: index + 1 })),
    variables: { state: "available", value: { revision: setter ? 1 : 0, sections: {
      caller: {
        revision: 0, value: connection.kind === "phone" ? { phone_number: connection.phoneNumber } : {},
        properties: [{ path: ["phone_number"], lastSetter: null }],
      },
      appointment: {
        revision: setter ? 1 : 0, value: setter ? { callback_requested: true } : {},
        properties: [{ path: ["callback_requested"], lastSetter: setter ? { source: "dtmf", eventId: setter, conversationItemId: setter } : null }],
      },
    } } },
  };
}

function session(number: number, caller: DialerCaller, previous = false, ended = false, incomplete = false) {
  const id = "test-" + String(number).padStart(6, "0");
  const presses: SamplePress[] = previous ? [{digit: "1", second: 6}] : [];
  if (ended) presses.push({digit: "6", second: 14});
  if (incomplete) presses.push({digit: "1", second: 15, menuChanged: true});
  let elapsed = ended ? 28 : previous ? 12 : 0;
  const original = ongoingSnapshot();
  const details = createCallDetailsStore(sample(original, id, caller, elapsed, presses, ended));
  if (incomplete) {
    const snapshot = details.getSnapshot();
    details.replaceBaseline({ ...snapshot, completeness: { ...snapshot.completeness, state: "incomplete", droppedLiveRecords: 2 } });
  }
  function refresh() { details.replaceBaseline(sample(original, id, caller, elapsed, presses, ended)); }
  return {
    id, caller, controller: { details }, timeZone: "UTC",
    tick() { elapsed++; refresh(); },
    press(digit: KeypadKey) { presses.push({digit, second: elapsed}); refresh(); },
    finish() { ended = true; refresh(); },
  };
}

/** A local fixture clock and synthetic inspection snapshots. No browser media or remote calls. */
export function useDialerFixture(scenario?: DialerScenario, source?: FlowSource, microphone: MicrophoneResponse = "Allow") {
  const initialCaller = previewCaller(source);
  const running = scenario === "loading" || scenario === "active" || scenario === "reconnecting" || scenario === "unconfirmed" ||
    scenario === "playback" || scenario === "interrupted";
  const initialPhase = scenario === "incomplete" ? "ended" : scenario === "connecting" || scenario === "ending" || scenario === "ended" ? scenario : "ready";
  const [phase, setPhase] = useState<DialerPhase>(running ? "active" : initialPhase);
  const [call, setCall] = useState(() => !initialCaller ? undefined : running || scenario === "ending" ? session(1, initialCaller, true)
    : scenario === "ended" || scenario === "previous" || scenario === "incomplete" ? session(1, initialCaller, true, true, scenario === "incomplete") : undefined);
  const next = useRef(2);
  const [pending, setPending] = useState<DialerCaller | "stop">();
  const [microphoneMuted, setMic] = useState(false);
  const [speakerMuted, setSpeaker] = useState(false);
  const [error, setError] = useState(scenario && initialErrors[scenario]);
  const [playbackBlocked, setPlaybackBlocked] = useState(scenario === "playback");
  const [keyStatus, setKeyStatus] = useState(scenario === "unconfirmed" ? "Key delivery unconfirmed. Check the conversation before pressing again." : undefined);
  useEffect(() => {
    if (phase !== "active" || !call || scenario === "reconnecting") return;
    const timer = window.setInterval(call.tick, 1000);
    return () => window.clearInterval(timer);
  }, [call, phase, scenario]);
  useEffect(() => {
    if (!pending) return;
    if (phase === "requesting") {
      if (microphone === "Waiting") return;
      if (microphone === "Block") {
        setPending(undefined);
        setError(microphoneBlocked);
        setPhase("ready");
      } else setPhase("connecting");
      return;
    }
    const timer = window.setTimeout(() => {
      if (pending !== "stop") {
        setCall(session(next.current++, pending));
        setPhase("active");
      } else {
        call?.finish();
        setPhase("ended");
      }
      setPending(undefined);
    }, phase === "connecting" ? 750 : 350);
    return () => window.clearTimeout(timer);
  }, [pending, phase, call, microphone]);
  function cancelStart() {
    setPending(undefined);
    setPhase("ready");
  }
  return (draft: FlowSource): Omit<DialerProps, "renderEditor" | "theme" | "flowName" | "draft"> => {
    const caller = previewCaller(draft);
    const handler = draft.incoming_call && draft.participants[draft.incoming_call.handled_by];
    const restriction = draft.outgoing_call ? "The dialer supports incoming flows only."
      : handler?.type === "human" && handler.connection.service === "web"
        ? "Browser calls to staff aren’t supported in the dialer. Choose a phone or SIP destination."
        : scenario && restrictions[scenario];
    const nextCaller = pending && pending !== "stop" ? pending : caller;
    return {
      caller: phase === "ready" || phase === "requesting" || phase === "connecting" ? nextCaller : call?.caller,
      initialMode: scenario === "editor" ? "editor" : "dialer", phase, microphoneMuted, speakerMuted, error, keyStatus,
      inspection: scenario === "loading" && phase === "active" && call?.id === "test-000001" ? undefined : call && { id: call.id, timeZone: call.timeZone, controller: call.controller,
        usageIncomplete: scenario === "incomplete" && call.id === "test-000001", reconnecting: scenario === "reconnecting" && phase === "active" },
      interrupted: scenario === "interrupted" && phase === "active" && call?.id === "test-000001",
      playbackBlocked: phase === "active" && playbackBlocked,
      blocked: restriction || (!caller ? "Choose an incoming connection in the editor." : undefined),
      onEdit() {
        if (phase === "requesting") cancelStart();
        if (phase === "ended") setPhase("ready");
      },
      onStart() {
        if (!caller) return;
        setError(undefined); setKeyStatus(undefined); setPlaybackBlocked(false); setMic(false); setSpeaker(false);
        setPhase(microphone === "Allow" ? "connecting" : "requesting"); setPending(caller);
      },
      onStop() {
        if (phase === "requesting" || phase === "connecting") { cancelStart(); return; }
        setPhase("ending"); setPending("stop");
      },
      onPress(digit) {
        if (scenario !== "reconnecting") call?.press(digit);
        setKeyStatus(scenario === "reconnecting" ? "Waiting for call events…" : "Last key pressed · " + digit);
      },
      onMicrophone() { setMic(value => !value); },
      onSpeaker() { if (playbackBlocked) setPlaybackBlocked(false); else setSpeaker(value => !value); },
    };
  };
}

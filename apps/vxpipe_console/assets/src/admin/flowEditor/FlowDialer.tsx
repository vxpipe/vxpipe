import { useEffect, useId, useRef, useState, type KeyboardEvent, type ReactNode, type Ref } from "react";
import { ArrowLeft, ChevronDown, ChevronUp, Headphones, LoaderCircle, Mic, MicOff, Phone, PhoneOff, Volume2, VolumeX, X } from "lucide-react";
import type { CallConsoleController, ParticipantConnection } from "@vxpipe/core";
import { CallArchiveIndicator } from "../CallArchiveIndicator";
import { InspectionConsole } from "../../InspectionConsole";
import type { EditorWorkspace } from "./flow-editor";
import {
  AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent, AlertDialogDescription,
  AlertDialogFooter, AlertDialogHeader, AlertDialogTitle,
} from "../components/ui/alert-dialog";
import { Button } from "../components/ui/button";
import { Badge } from "../components/ui/badge";
import type { KeypadKey } from "./keypad-actions";
import "./flow-dialer.css";

export type DialerPhase = "ready" | "requesting" | "connecting" | "active" | "ending" | "ended";
export type DialerCaller = Extract<ParticipantConnection, { kind: "phone" | "webrtc" }>;
export type DialerProps = {
  draft: EditorWorkspace["draft"];
  caller?: DialerCaller;
  flowName: string;
  theme: "light" | "dark";
  phase: DialerPhase;
  initialMode?: "editor" | "dialer";
  inspection?: {
    id: string;
    controller: Pick<CallConsoleController, "details" | "history" | "latency">;
    tenantKey?: string;
    timeZone: string;
    reconnecting?: boolean;
    usageIncomplete?: boolean;
  };
  blocked?: string;
  error?: string;
  keyStatus?: string;
  microphoneMuted: boolean;
  speakerMuted: boolean;
  playbackBlocked?: boolean;
  interrupted?: boolean;
  onEdit: () => void;
  onStart: () => void;
  onStop: () => void;
  onPress: (key: KeypadKey) => void;
  onMicrophone: () => void;
  onSpeaker: () => void;
  renderEditor: (actions: ReactNode, fromReview: ReactNode) => ReactNode;
};

const keys: [KeypadKey, string][] = [
  ["1", ""], ["2", "ABC"], ["3", "DEF"],
  ["4", "GHI"], ["5", "JKL"], ["6", "MNO"],
  ["7", "PQRS"], ["8", "TUV"], ["9", "WXYZ"],
  ["*", ""], ["0", ""], ["#", ""],
];

const microphoneHint = "Allow microphone access in your browser to continue.";

function DialerInspection({ inspection, phase, theme }: Pick<DialerProps, "inspection" | "phase" | "theme">) {
  const requesting = phase === "requesting";
  const connecting = phase === "connecting";
  const loading = phase === "active" || phase === "ending" || phase === "ended";
  if (!inspection) return <>
    <h2 className="dialer-row">Call details</h2>
    <div className="dialer-empty" role="status" aria-busy={connecting || loading}>
      {requesting ? <Mic aria-hidden /> : connecting || loading ? <LoaderCircle aria-hidden className="animate-spin motion-reduce:animate-none" /> : <Phone aria-hidden />}
      <p>{requesting ? "Waiting for microphone access" : connecting ? "Connecting…" : loading ? "Loading call details…" : "No test calls yet"}</p>
      <span>{requesting ? microphoneHint : connecting ? "Waiting for browser audio." : loading ? "Waiting for call events." : "Start a call to see the transcript, keypad actions and transfers here."}</span>
    </div>
  </>;
  const previous = phase === "ready" || requesting || connecting;
  return <InspectionConsole key={inspection.id}
    controller={inspection.controller} tenantKey={inspection.tenantKey}
    reconnecting={inspection.reconnecting} timeZone={inspection.timeZone} theme={theme} layout="fill"
    initialHistoryFilters={{ events: "Call events", tools: "With details", audioQuality: "Hide" }}
    headerContext={<>
      <h2 className="dialer-identity">{previous ? "Previous call" : "Call details"}</h2>
      <CallArchiveIndicator details={inspection.controller.details} usageIncomplete={inspection.usageIncomplete} />
    </>} />;
}

function DialerControls({ panel, callButton, draft, phase, inspection, onPress, onStart, onStop, onMicrophone, onSpeaker, microphoneMuted, speakerMuted,
  blocked, error, keyStatus, saving, interrupted, playbackBlocked }: DialerProps & { saving: boolean; panel: Ref<HTMLElement>; callButton: Ref<HTMLButtonElement> }) {
  const padId = useId();
  const [showKeys, setShowKeys] = useState<boolean>();
  const active = phase === "active";
  const keysEnabled = active && !interrupted;
  const soundLabel = playbackBlocked ? "Enable sound" : speakerMuted ? "Turn speaker on" : "Turn speaker off";
  const ending = phase === "ending";
  const starting = phase === "requesting" || phase === "connecting";
  const idle = !(active || starting || ending);
  const alert = active && interrupted ? "Reconnecting audio. Keys will work when you’re connected."
    : active && playbackBlocked ? "Playback blocked. The call continues. Enable sound to listen."
    : error ?? (idle ? blocked : undefined);
  const expanded = showKeys ?? active;
  const action = saving ? "Saving draft…" : { ending: "Ending…", active: "End call", requesting: "Cancel", connecting: "Cancel", ended: "Call again", ready: "Start call" }[phase];
  const spinning = saving || ending;
  const Icon = spinning ? LoaderCircle : starting ? X : active ? PhoneOff : Phone;

  // Limit shortcuts to the phone. The editor, filters and other inputs keep their own keys.
  function press(event: KeyboardEvent<HTMLElement>) {
    if (event.repeat && event.key === "Enter") event.preventDefault();
    if (!keysEnabled || event.defaultPrevented || event.repeat || event.nativeEvent.isComposing ||
        event.altKey || event.ctrlKey || event.metaKey) return;
    const match = keys.find(([digit]) => digit === event.key);
    if (match) {
      event.preventDefault();
      onPress(match[0]);
    }
  }

  return <aside ref={panel} tabIndex={-1} aria-label="Caller controls" className="dialer-panel" data-idle={idle} onKeyDown={press}>
    <div className="dialer-row">
      <h2>Keypad</h2>
      <span>DTMF</span>
      <Button variant="ghost" size="sm" className="dialer-toggle" aria-expanded={expanded} aria-controls={padId}
        onClick={() => setShowKeys(!expanded)}>
        {expanded ? <ChevronDown /> : <ChevronUp />}{expanded ? "Hide keypad" : "Show keypad"}
      </Button>
    </div>
    <div className="dialer-controls">
      <div id={padId} role="group" aria-label="Phone keypad" className="dialer-keys" data-collapsed={!expanded}>
        {keys.map(([digit, letters]) => <button key={digit} type="button" disabled={!keysEnabled}
          aria-label={`Key ${digit}`} onClick={() => onPress(digit)}>
          <span>{digit}</span>{(letters || digit === "1") && <small aria-hidden>{letters || "\u00a0"}</small>}
        </button>)}
      </div>
      <div className="dialer-actions">
        <Button variant="outline" aria-pressed={microphoneMuted} disabled={!active}
          data-muted={microphoneMuted} aria-label={microphoneMuted ? "Unmute microphone" : "Mute microphone"} onClick={onMicrophone}>
          {microphoneMuted ? <MicOff /> : <Mic />} {microphoneMuted ? "Unmute" : "Mute"}
        </Button>
        <Button variant="outline" aria-pressed={!speakerMuted && !playbackBlocked} disabled={!active}
          data-muted={speakerMuted || playbackBlocked} aria-label={soundLabel} onClick={onSpeaker}>
          {speakerMuted || playbackBlocked ? <VolumeX /> : <Volume2 />} {playbackBlocked ? "Enable sound" : speakerMuted ? "Sound off" : "Sound on"}
        </Button>
        <Button ref={callButton} aria-haspopup={idle && draft.dirty ? "dialog" : undefined} className="dialer-call" variant={starting ? "outline" : "default"}
          data-active={active || ending} aria-busy={spinning} disabled={saving || ending || (idle && !!blocked)}
          onClick={() => { setShowKeys(undefined); if (idle) onStart(); else onStop(); }}>
          <Icon className={spinning ? "animate-spin motion-reduce:animate-none" : ""} /> {action}
        </Button>
      </div>
      {saving ? <p role="status">Saving your changes before the call.</p> :
        alert ? <p role="alert">{alert}</p> :
        <p role="status">{active ? keyStatus ?? "Focus the keypad to type 0–9, * or #." :
          phase === "requesting" ? inspection ? microphoneHint : "Your call hasn’t started yet." :
          starting ? "Connecting to the saved draft…" : ending ? "Waiting for hangup confirmation…" :
          "Uses your microphone. Model charges may apply."}</p>}
    </div>
  </aside>;
}

/** Both panes stay mounted so inspecting a flow never resets a running test or scroll position. */
export function FlowDialer(props: DialerProps) {
  const { caller, draft, onStart } = props;
  const blocked = draft.resolveBeforeStart ?? (draft.readOnly ? "You need edit access to test this flow." : props.blocked);
  const panel = useRef<HTMLElement>(null);
  const callButton = useRef<HTMLButtonElement>(null);
  const [confirmation, setConfirmation] = useState<number>();
  const [requested, setRequested] = useState<{ version: number; waiting: boolean; confirmed: boolean }>();
  const [saveError, setSaveError] = useState<string>();
  useEffect(() => {
    // A cached page can resume with the editor save still in flight. Let
    // the save finish without carrying the call request across departure.
    const withdraw = () => {
      setConfirmation(undefined);
      setRequested(undefined);
    };
    window.addEventListener("pagehide", withdraw);
    return () => window.removeEventListener("pagehide", withdraw);
  }, []);
  useEffect(() => {
    // A manual save of this edit may finish while the operator is deciding.
    // Keep the choice open and reuse the saved revision if they proceed.
    if (blocked || confirmation !== draft.editVersion) setConfirmation(undefined);
  }, [blocked, confirmation, draft.editVersion]);
  // The disabled save button cannot receive focus as the dialog closes.
  // Leave focus alone if the operator moved elsewhere while waiting.
  useEffect(() => {
    if (!requested && document.activeElement === panel.current) callButton.current?.focus();
  }, [requested]);
  function requestCall() {
    if (blocked || requested || confirmation !== undefined) return;
    if (draft.dirty) setConfirmation(draft.editVersion);
    else startCall();
  }
  function startCall() {
    if (blocked || requested) return;
    setSaveError(undefined);
    if (!draft.dirty && !draft.busy) { onStart(); return; }
    // A clean draft can also be waiting on an earlier write, without a dialog.
    if (document.activeElement === callButton.current) panel.current?.focus();
    setRequested({ version: draft.editVersion, waiting: draft.busy, confirmed: draft.dirty });
    if (!draft.busy) draft.save();
  }
  useEffect(() => {
    if (!requested) return;
    if (requested.version !== draft.editVersion || blocked) {
      setRequested(undefined);
      return;
    }
    if (draft.busy) return;
    // A previous save may cover an older edit. Submit the clicked version just once.
    if (!draft.error && draft.dirty && requested.waiting) {
      if (requested.confirmed) {
        setRequested({ ...requested, waiting: false });
        draft.save();
      } else {
        // An earlier save can turn a clean draft into one that needs consent.
        setRequested(undefined);
        setConfirmation(requested.version);
      }
      return;
    }
    setRequested(undefined);
    if (draft.error || draft.dirty) setSaveError(draft.error ?? "Couldn’t save the latest changes. Try again.");
    else onStart();
  }, [requested, draft, blocked, onStart]);
  const [returnLabel, setReturnLabel] = useState("Editor");
  const [editing, setEditing] = useState(props.initialMode === "editor");
  const editorButton = useRef<HTMLButtonElement>(null);
  const dialerButton = useRef<HTMLButtonElement>(null);
  const active = props.phase === "active";
  const busy = props.phase === "connecting" || props.phase === "ending";
  function switchMode(next: boolean) {
    if (next) {
      // A save can finish in the editor. Returning there withdraws the request to call.
      setRequested(undefined);
      setConfirmation(undefined);
      setSaveError(undefined);
      draft.revisit?.();
      props.onEdit();
    }
    setEditing(next);
    requestAnimationFrame(() => (next ? dialerButton : editorButton).current?.focus());
  }
  const actions = (label: string) => <div className="dialer-return" data-active={active}>
    <Button ref={dialerButton} title="Dialer" aria-label="Dialer" variant="ghost" className="transition-colors" onClick={() => { setReturnLabel(label); switchMode(false); }}>
      <Phone /><span className="dialer-label">Dialer</span>{active && <span className="dialer-live">Live</span>}{busy && <LoaderCircle className="animate-spin motion-reduce:animate-none" />}
    </Button>
    {active && <Button variant="ghost" aria-label={props.microphoneMuted ? "Unmute microphone" : "Mute microphone"} onClick={props.onMicrophone}>
      {props.microphoneMuted ? <MicOff /> : <Mic />}
    </Button>}
    {(active || props.phase === "connecting") && <Button variant="ghost" aria-label={active ? "End call" : "Cancel"} onClick={props.onStop}>
      <PhoneOff className="text-destructive" />
    </Button>}
  </div>;
  return <div className="flow-dialer">
    <div className="dialer-pane" inert={!editing} aria-hidden={!editing}>{props.renderEditor(actions("Editor"), actions("Review"))}</div>
    <section className="dialer-pane dialer-workspace" aria-label="Flow dialer" inert={editing} aria-hidden={editing}>
      <header className="dialer-heading">
        <Button variant="ghost" ref={editorButton} className="transition-colors" onClick={() => switchMode(true)}><ArrowLeft />{returnLabel}</Button>
        <h1 title={props.flowName}>{props.flowName}</h1>
        <Badge variant="secondary" className="dialer-draft">{draft.dirty && !active ? "Draft" : "Saved draft"}</Badge>
        {caller && <span className="dialer-connection">
          {caller.kind === "phone" ? <>
            <Phone aria-hidden /><span>Test caller</span><bdi>{caller.phoneNumber}</bdi>
          </> : <><Headphones aria-hidden />WebRTC</>}
        </span>}
      </header>
      <section aria-label="Call details" className="dialer-details" data-reconnecting={props.inspection?.reconnecting}>
        <DialerInspection {...props} />
      </section>
      <DialerControls {...props} panel={panel} callButton={callButton} onStart={requestCall} blocked={blocked} saving={!!requested} error={saveError ?? props.error} />
    </section>
    <AlertDialog open={confirmation !== undefined} onOpenChange={open => { if (!open) setConfirmation(undefined); }}>
      <AlertDialogContent onCloseAutoFocus={event => {
        event.preventDefault();
        if (callButton.current?.disabled) panel.current?.focus();
        else callButton.current?.focus();
      }}>
        <AlertDialogHeader>
          <AlertDialogTitle>Save draft before calling?</AlertDialogTitle>
          <AlertDialogDescription>
            Save your changes as a draft to start this test call. This won’t publish the flow.
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel>Cancel</AlertDialogCancel>
          <AlertDialogAction onClick={() => {
            if (confirmation === draft.editVersion) startCall();
          }}>Save draft &amp; Proceed</AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  </div>;
}

import { speechToTextLabel } from "./participant-fields";
import { AgentTranscriptionField } from "./agent-transcription-selector";
import { agentSpeechModel } from "./validationPolicies";
import { useId } from "react";
import type { CatalogCapability, ModelCatalog } from "../modelCatalog";
import { CapabilityFields } from "./capability-fields";
import { participant, setAgentTranscript, setCapability } from "./edits";
import type { InspectorProps } from "./inspectorTypes";

const labels: Record<CatalogCapability, string> = { speech_to_text: speechToTextLabel, text_to_speech: "Text to speech", speech_to_speech: "Speech to speech", llm: "Language model", decisions: "Decisions" };
export function ParticipantCapabilities({ document, onChange, issues, participantKey, catalog, kinds = ["speech_to_text"], llmHint, required = false, disabled = false }: InspectorProps & { participantKey: string; catalog: ModelCatalog; kinds?: CatalogCapability[]; llmHint?: string; required?: boolean; disabled?: boolean }) {
  const target = participant(document.source, participantKey);
  const fields = kinds.map(kind => {
    if (kind === "speech_to_text" && target.type === "agent") {
      const streaming = agentSpeechModel(document.source, target, catalog)?.requires_streaming_agent_transcription === true;
      return { kind, field: <AgentTranscriptionField streaming={streaming} catalog={catalog}
        callModel={document.source.defaults?.capabilities?.speech_to_text} inherit={target.inherit_speech_to_text}
        value={target.capabilities?.speech_to_text} path={["participants", participantKey, "capabilities", kind]}
        issues={issues} disabled={document.readOnly || disabled}
        onChange={selection => onChange(setAgentTranscript(document, participantKey, selection))} /> };
    }
    const inherited = document.source.defaults?.capabilities?.[kind];
    const field = (
      <CapabilityFields conversationLanguages={document.source.conversation_languages} kind={kind} path={["participants", participantKey, "capabilities", kind]} value={target.capabilities?.[kind] ?? inherited} catalog={catalog} issues={issues} disabled={document.readOnly || disabled}
        inherited={inherited} defaultLabel={required && !inherited ? "Choose provider" : "Not configured"} defaultDisabled={required && !inherited}
        modelHint={kind === "speech_to_speech" && llmHint ? "This speech model needs a language model too" : undefined}
        onChange={(selection) => onChange(setCapability(document, participantKey, kind, selection))} />
    );
    return { kind, field, hint: kind === "llm" ? llmHint : undefined };
  });
  return <ParticipantCapabilitiesView human={target.type === "human"} fields={fields} />;
}

export function ParticipantCapabilitiesView({ human, fields }: {
  human: boolean;
  fields: { kind: CatalogCapability; field: React.ReactNode; hint?: string }[];
}) {
  const id = useId();
  return <div className="space-y-6">{fields.map(({ kind, field, hint }) => {
    const label = labels[kind];
    const hintId = hint ? `${id}-${kind}` : undefined;
    return <section key={kind} aria-label={label} aria-describedby={hintId} className="space-y-3 border-t pt-4">
      <h3 className="text-sm font-semibold">{label}</h3>
      {hint && <p id={hintId} className="text-xs text-muted-foreground">{hint}</p>}
      {kind === "speech_to_text" && !human && <p className="text-xs text-muted-foreground">Transcribe what the caller hears. Use the model from call settings or choose another provider.</p>}
      {kind === "speech_to_text" && human && <p className="text-xs text-muted-foreground">Inherit uses the call recognizer. Choose a provider to override it for this person. Media settings control transcript storage and delivery.</p>}
      {kind === "text_to_speech" && human && <p className="text-xs text-muted-foreground">Inherit uses the call Text-to-Speech voice for the private briefing. Choose a provider to override it for this person.</p>}
      {field}
    </section>;
  })}</div>;
}

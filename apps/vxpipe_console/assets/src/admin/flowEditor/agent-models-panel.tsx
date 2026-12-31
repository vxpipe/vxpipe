import { agentSpeechModel } from "./validationPolicies";
import type { CatalogCapability, ModelCatalog } from "../modelCatalog";
import { type AgentModelMode, agentModelKinds, agentModelMode, selectedAgentModelMode, setAgentModelMode, speechRequiresLlm } from "./agent-models";
import { agent } from "./edits";
import { DecisionsAgentField } from "./decisions-field";
import { ModelTypeField } from "./model-type-field";
import type { InspectorProps } from "./inspectorTypes";
import { ParticipantCapabilities } from "./participant-capabilities";

export function AgentModelsPanel(props: InspectorProps & { participantKey: string; catalog: ModelCatalog }) {
  const { document, participantKey, onChange, issues } = props;
  const target = agent(document.source, participantKey);
  const selected = selectedAgentModelMode(target);
  const effective = agentModelMode(document.source, participantKey);
  const stored = target.capabilities ?? {};
  const defaults = document.source.defaults?.capabilities;
  const needsLlm = effective === "speech_to_speech" && speechRequiresLlm(props.catalog, stored.speech_to_speech ?? defaults?.speech_to_speech);
  const activeKinds: CatalogCapability[] = needsLlm ? ["speech_to_speech", "llm"] : agentModelKinds[effective];
  const needsTranscription = agentSpeechModel(document.source, target, props.catalog)?.requires_output_stt;
  const kinds = needsTranscription ? [...activeKinds, "speech_to_text" as const] : activeKinds;
  const inactiveKinds = (effective === "llm" ? agentModelKinds.speech_to_speech : agentModelKinds.llm)
    .filter((kind) => !activeKinds.includes(kind) && Object.hasOwn(stored, kind));
  const llmHint = stored.llm ? "Set for this agent."
    : defaults?.llm ? "Inherited from call settings."
    : "Required for replies. Choose a provider and model.";
  return <AgentModelsPanelView {...{ participantKey, issues, selected }} readOnly={document.readOnly}
    hideModeHint={needsLlm || needsTranscription}
    onMode={mode => onChange(setAgentModelMode(document, participantKey, mode))}
    active={<ParticipantCapabilities key={effective} {...props} kinds={kinds} llmHint={needsLlm ? llmHint : undefined} required />}
    inactive={inactiveKinds.map(kind => ({ kind, field: <ParticipantCapabilities {...props} kinds={[kind]} required={false} /> }))}
    decisions={<DecisionsAgentField {...props} participantKey={participantKey} />} />;
}

export function AgentModelsPanelView({ participantKey, issues, selected, hideModeHint, readOnly, onMode, active, inactive, decisions }: {
  participantKey: string;
  issues?: InspectorProps["issues"];
  selected: AgentModelMode | "inherit";
  hideModeHint?: boolean;
  readOnly: boolean;
  onMode: (mode: AgentModelMode | "inherit") => void;
  active: React.ReactNode;
  inactive: { kind: CatalogCapability; field: React.ReactNode }[];
  decisions: React.ReactNode;
}) {
  return <div className="space-y-5">
    <ModelTypeField path={["participants", participantKey, "model_type"]} issues={issues} disabled={readOnly} value={selected}
      onInherit={() => onMode("inherit")}
      hint={hideModeHint ? undefined : selected === "inherit" ? "Inherits the call response path. Stored selections are kept and remain editable." : selected === "speech_to_speech" ? "One model handles speech input and speech output." : "Choose an LLM for responses and Text-to-Speech for this agent's voice."}
      onSelect={onMode} />
    {active}
    {inactive.length > 0 && <div className="space-y-3">
      <p className="text-xs text-muted-foreground">Inactive selections are kept for round-trip and stay editable. They are not used until this agent switches to their path.</p>
      {inactive.map(({ kind, field }) => <div key={kind} className="space-y-1">
        <p className="text-xs text-muted-foreground">Inactive</p>
        {field}
      </div>)}
    </div>}
    {decisions}
  </div>;
}

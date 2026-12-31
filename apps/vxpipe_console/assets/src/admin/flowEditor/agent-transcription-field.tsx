import { useContext } from "react";
import type { RecognitionModels } from "./agent-recognizers";
import { capabilityProviderName } from "../setupCatalog";
import { Skeleton } from "../components/ui/skeleton";
import { CredentialNamesContext } from "./credential-names";
import { ChoiceField } from "./editor-fields";
import { ModelField } from "./model-field";
import { recommendedSelection, selectionForModel } from "./seed";
import type { CapabilitySelection, SourceIssue } from "./types";

type Props = {
  status: "loading" | "ready" | "error";
  retry: () => void;
  providers: RecognitionModels;
  value?: CapabilitySelection;
  inherit?: boolean;
  callModel?: CapabilitySelection;
  path: string[];
  issues?: SourceIssue[];
  disabled?: boolean;
  onChange: (selection?: CapabilitySelection | "inherit") => void;
};

export function AgentTranscriptionFieldView({ status, retry, providers, value, inherit, callModel, path, issues, disabled, onChange }: Props) {
  const names = useContext(CredentialNamesContext);
  const selected = inherit ? callModel : value;
  const models = selected && Object.hasOwn(providers, selected.provider) ? providers[selected.provider]! : [];
  const active = models.find(model => model.id === selected?.model);
  const choices = [
    { value: "", label: "Not configured" },
    { value: "inherit", label: "Inherit from call settings" },
    ...(!inherit && value && !Object.hasOwn(providers, value.provider)
      ? [{ value: value.provider, label: `${capabilityProviderName(value.provider)} (saved)`, disabled: true }]
      : []),
    ...Object.keys(providers).sort().map(id => ({ value: id, label: capabilityProviderName(id) })),
  ];

  function choose(provider: string) {
    if (!provider || provider === "inherit") return onChange(provider ? "inherit" : undefined);
    onChange(recommendedSelection({ speech_to_text: providers }, "speech_to_text", provider, names));
  }

  return <div className="space-y-2" aria-busy={status === "loading"}>
    <ChoiceField label="Provider" path={[...path, "provider"]} issues={issues} choices={choices} disabled={disabled}
      value={inherit ? "inherit" : value?.provider ?? ""} onChange={choose} />
    {status === "loading" && <div role="status" aria-label="Loading compatible recognizers"><Skeleton className="h-10" /></div>}
    {status === "error" && <p role="alert" className="text-xs text-destructive">Some recognizers could not load. <button type="button" className="underline" onClick={retry}>Retry</button></p>}
    {inherit && active && callModel && <p className="text-xs text-muted-foreground">{capabilityProviderName(callModel.provider)} · {active.name}</p>}
    {!inherit && value && <ModelField path={[...path, "model"]} issues={issues} disabled={disabled || !models.length}
      value={value.model} models={models} onChange={id => {
        const model = models.find(item => item.id === id);
        if (model) onChange({ ...selectionForModel(value.provider, model, "speech_to_text"), credential_name: value.credential_name });
      }} />}
    {status === "ready" && !active && (inherit || value) && <p role="alert" className="text-xs text-destructive">
      {inherit ? "Choose a compatible speech-to-text model in Call settings or select a provider here." : "The saved model is unavailable for agent speech."}
    </p>}
    {status === "ready" && choices.length === 2 && !inherit && !value &&
      <p role="status" className="text-xs text-muted-foreground">Connect a compatible speech-to-text provider in Integrations to enable transcripts.</p>}
  </div>;
}

import type { CatalogCapability, ModelCatalog } from "../modelCatalog";
import { editSource } from "./editSource";
import { agent } from "./edits";
import type { AgentParticipant, CapabilitySelection, FlowSource, SourceDocument } from "./types";

export type AgentModelMode = "llm" | "speech_to_speech";
export const agentModelKinds: Record<AgentModelMode, CatalogCapability[]> = {
  llm: ["model_inference", "text_to_speech"],
  speech_to_speech: ["speech_to_speech"],
};

export function speechRequiresLlm(catalog: ModelCatalog, selection?: CapabilitySelection): boolean {
  const providers = catalog.speech_to_speech;
  if (!selection || !providers || !Object.hasOwn(providers, selection.provider)) return false;
  return providers[selection.provider]?.find(model => model.id === selection.model)?.requires_llm === true;
}

export function selectedAgentModelMode(target: AgentParticipant): AgentModelMode | "inherit" {
  return target.model_type ?? "inherit";
}

export function agentModelMode(source: FlowSource, key: string): AgentModelMode {
  const selected = selectedAgentModelMode(agent(source, key));
  if (selected !== "inherit") return selected;
  return source.defaults?.model_type ?? "llm";
}

export function setAgentModelMode(document: SourceDocument, key: string, mode: AgentModelMode | "inherit"): SourceDocument {
  return editSource(document, (source) => {
    const target = agent(source, key);
    if (mode === "inherit") {
      delete target.model_type;
      return;
    }
    target.model_type = mode;
  });
}

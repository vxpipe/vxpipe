import type { ModelCatalog } from "../modelCatalog";
import { agentModelMode } from "./agent-models";
import { effectiveParticipantName } from "./participant-names";
import type { FlowSource } from "./types";

export function callerSelection(source: FlowSource) {
  const key = source.incoming_call?.caller ?? source.outgoing_call?.callee ?? source.entry_caller;
  const person = key ? source.participants[key] : undefined;
  return { key, selection: person?.capabilities?.speech_to_text ?? source.defaults?.capabilities?.speech_to_text };
}

export function callerTranscription(source: FlowSource, catalog: ModelCatalog) {
  const defaults = source.defaults?.capabilities;
  const agents = Object.entries(source.participants).flatMap(([key, person]) => {
    if (person.type !== "agent") return [];
    const name = effectiveParticipantName(source, key);
    if (agentModelMode(source, key) === "llm") {
      return [{ key, name, needs: true, speech: false, reason: "to understand the caller" }];
    }
    const selected = person.capabilities?.speech_to_speech ?? defaults?.speech_to_speech;
    const control = selected?.options?.turn_control;
    if (control === "external" || control === "hybrid") {
      return [{ key, name, needs: true, speech: true, reason: "for " + control + " turn control" }];
    }
    const models = selected && catalog.speech_to_speech?.[selected.provider];
    const needs = Array.isArray(models) ? models.find(item => item.id === selected?.model)?.requires_input_stt : undefined;
    return [{ key, name, needs, speech: true, reason: "because their speech model needs a separate transcript" }];
  });
  const requirement = agents.some(a => a.needs) ? "Required" : agents.some(a => a.needs === undefined) ? "Unconfirmed" : "Optional";
  return { agents, requirement };
}

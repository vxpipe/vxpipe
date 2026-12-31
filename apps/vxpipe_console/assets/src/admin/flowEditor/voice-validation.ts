import { transcriptSelectionIssues } from "./validationPolicies";
import { speechRequiresLlm } from "./agent-models";
import type { ModelCatalog } from "../modelCatalog";
import type { FlowSource, CapabilitySelection, SourceIssue } from "./types";

export function voiceSelectionIssues(source: FlowSource, catalog: ModelCatalog): SourceIssue[] {
  const issues = transcriptSelectionIssues(source, catalog);
  function check(selection: CapabilitySelection | undefined, path: string[]) {
    const providers = catalog.text_to_speech;
    if (typeof selection?.provider !== "string" || !providers || !Object.hasOwn(providers, selection.provider)) return;
    const model = providers[selection.provider]?.find(model => model.id === selection.model);
    if (!model?.voices) return;
    const parameter = model.voices.parameter;
    const voice = selection.options?.[parameter];
    if (typeof voice !== "string" || !voice.trim()) {
      issues.push({ code: "tts_voice_required", path: [...path, "options", parameter],
        reason: "Choose a voice before saving or publishing." });
    }
  }
  check(source.defaults?.capabilities?.text_to_speech, ["defaults", "capabilities", "text_to_speech"]);
  for (const [key, participant] of Object.entries(source.participants ?? {})) {
    check(participant?.capabilities?.text_to_speech, ["participants", key, "capabilities", "text_to_speech"]);
    if (participant?.type !== "agent" || (participant.model_type ?? source.defaults?.model_type) !== "speech_to_speech") continue;
    const defaults = source.defaults?.capabilities;
    const speech = participant.capabilities?.speech_to_speech ?? defaults?.speech_to_speech;
    if (speechRequiresLlm(catalog, speech) && !(participant.capabilities?.llm ?? defaults?.llm)) {
      issues.push({ code: "missing_model_selection", path: ["defaults", "capabilities", "llm"],
        reason: `${key} requires llm for agent replies.` });
    }
  }
  return issues;
}

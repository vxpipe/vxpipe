import type { CatalogCapability, ModelCatalog } from "../modelCatalog";
import { minuteAmount, modelRate, type Rates } from "./modelRate";
import { agentModelMode } from "./agent-models";
import { needsBriefing } from "./briefing-required";
import { effectiveParticipantName } from "./participant-names";
import { callerSelection, callerTranscription } from "./callerTranscription";
import type { CostPreview, PriceRow } from "./ReviewCost";
import type { CapabilitySelection, FlowSource } from "./types";

// Prices are optional. The model inventory comes from the current flow.
type Provider = { models: Record<string, Partial<Record<CatalogCapability, Rates>>> };
export type PriceCatalog = {
  schema_version: number;
  currency: string;
  providers: Record<string, Provider>;
  as_of?: string;
};
const names: Record<string, string> = {
  google: "Google", openai: "OpenAI", deepgram: "Deepgram", elevenlabs: "ElevenLabs", fish_audio: "Fish Audio", jev: "Jev",
};
const groups: Record<CatalogCapability, string> = {
  llm: "Language model (LLM)", text_to_speech: "Text-to-speech (TTS)", speech_to_text: "Speech-to-text (STT)",
  speech_to_speech: "Speech-to-speech", decisions: "Decisions",
};

export function modelPrices(source: FlowSource, catalog: ModelCatalog, pricing?: PriceCatalog): CostPreview {
  const providers = pricing?.currency === "USD" && pricing.schema_version === 1 ? pricing.providers : undefined;
  const rows = new Map<string, PriceRow>();
  const defaults = source.defaults?.capabilities;
  const { agents, requirement } = callerTranscription(source, catalog);
  const { key: callerKey, selection: recognizer } = callerSelection(source);
  let incomplete = !recognizer && requirement !== "Optional";
  function addModel(kind: CatalogCapability, selection: CapabilitySelection | undefined, agent: string, conversational = true) {
    const { provider = "", model = "" } = selection ?? {};
    const id = JSON.stringify([kind, provider, model]);
    const rates = providers?.[provider]?.models?.[model]?.[kind];
    const rate = modelRate(kind, rates);
    if (conversational && rate?.minute === undefined) incomplete = true;
    const models = catalog[kind]?.[provider];
    const label = Array.isArray(models) && models.find(item => item.id === model)?.name;
    const row = rows.get(id) ?? {
      id, kind, provider: Object.hasOwn(names, provider) ? names[provider] : provider,
      model: label || "Unknown", savedId: !label && model ? model : undefined,
      agents: [] as string[], rate: rate?.text,
    };
    row.agents.push(agent);
    rows.set(id, row);
    return rate?.minute ?? 0;
  }

  // Each end represents one complete agent configuration plus the same caller stream.
  const caller = recognizer || requirement === "Required" ? addModel("speech_to_text", recognizer, "Entire call") : 0;
  const totals: { name: string; minute: number }[] = [];
  for (const { key, name } of agents) {
    const participant = source.participants[key];
    if (participant.type !== "agent") continue;
    const selection = (kind: CatalogCapability) => participant.capabilities?.[kind] ?? defaults?.[kind];
    const speech = agentModelMode(source, key) === "speech_to_speech";
    let minute = caller;
    let needsLlm: boolean | undefined = true;
    if (speech) {
      const selected = selection("speech_to_speech");
      minute += addModel("speech_to_speech", selected, name);
      const models = selected && catalog.speech_to_speech?.[selected.provider];
      needsLlm = Array.isArray(models) ? models.find(m => m.id === selected?.model)?.requires_llm : undefined;
      if (needsLlm === undefined) incomplete = true;
    }
    if (needsLlm) {
      minute += addModel("llm", selection("llm"), name);
    }
    if (!speech) {
      minute += addModel("text_to_speech", selection("text_to_speech"), name);
    }
    if (Object.values(participant.guardrails ?? {}).some(questions => questions.length)) {
      minute += addModel("decisions", defaults?.decisions, name);
    }
    totals.push({ name, minute });
  }
  // One-off openings and staff participation have no assumed duration in
  // the agent conversation minute. Keep their rates in the inventory.
  for (const [key, participant] of Object.entries(source.participants)) {
    if (participant.type === "agent" || key === callerKey) continue;
    const voice = participant.capabilities?.text_to_speech ?? defaults?.text_to_speech;
    if (participant.type === "entry") {
      if (participant.opening?.type === "text") addModel("text_to_speech", voice, "Entry", false);
      continue;
    }
    const name = effectiveParticipantName(source, key);
    const stt = participant.capabilities?.speech_to_text ?? defaults?.speech_to_text;
    if (stt) addModel("speech_to_text", stt, name, false);
    if (needsBriefing(source, key)) addModel("text_to_speech", voice, name, false);
  }
  totals.sort((a, b) => a.minute - b.minute);
  const low = totals[0], high = totals.at(-1);
  let range: string | undefined;
  let explanation = !providers ? "Model prices are not available yet." : "We don’t have enough pricing or usage details to estimate a minute.";
  if (!incomplete && low && high) {
    const same = minuteAmount(low.minute) === minuteAmount(high.minute);
    range = (same ? minuteAmount(low.minute) : minuteAmount(low.minute) + "–" + minuteAmount(high.minute)) + "/min";
    explanation = same ? "Estimated for one minute of conversation." :
      "Lower when " + low.name + " speaks most, higher when " + high.name + " does.";
  }
  return {
    range, explanation, asOf: pricing?.as_of,
    groups: Object.entries(groups).flatMap(([kind, label]) => {
      const models = [...rows.values()].filter(row => row.kind === kind);
      return models.length ? [{ label, models }] : [];
    }),
  };
}

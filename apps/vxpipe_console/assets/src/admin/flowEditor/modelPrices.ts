import type { CatalogCapability, ModelCatalog } from "../modelCatalog";
import { minuteAmount, modelRate, type ModelRate } from "./modelRate";
import type { PriceCatalog } from "./priceCatalog";
import { agentModelMode } from "./agent-models";
import { needsBriefing } from "./briefing-required";
import { effectiveParticipantName } from "./participant-names";
import { callerSelection, callerTranscription } from "./callerTranscription";
import type { CostPreview, PriceRow } from "./ReviewCost";
import type { CapabilitySelection, FlowSource } from "./types";

const names: Record<string, string> = {
  google: "Google", openai: "OpenAI", deepseek: "DeepSeek", deepgram: "Deepgram", elevenlabs: "ElevenLabs", fish_audio: "Fish Audio", jev: "Jev",
};
const groups: Record<CatalogCapability, string> = {
  llm: "Language model (LLM)", text_to_speech: "Text-to-speech (TTS)", speech_to_text: "Speech-to-text (STT)",
  speech_to_speech: "Speech-to-speech (STS)", decisions: "Decisions",
};

export function modelPrices(
  source: FlowSource, catalog: ModelCatalog, pricing?: PriceCatalog, today = new Date().toISOString().slice(0, 10),
): CostPreview {
  const providers = pricing?.currency === "USD" && pricing.schema_version === 1 ? pricing.providers : undefined;
  const rows = new Map<string, PriceRow>();
  const defaults = source.defaults?.capabilities;
  const { agents, requirement } = callerTranscription(source, catalog);
  const { key: callerKey, selection: recognizer } = callerSelection(source);
  let incomplete = !recognizer && requirement !== "Optional";
  let dated = false;
  function addModel(kind: CatalogCapability, selection: CapabilitySelection | undefined, agent: string | null, conversational = true) {
    const { provider = "", model = "" } = selection ?? {};
    const id = JSON.stringify([kind, provider, model]);
    const rates = providers?.[provider]?.models?.[model]?.[kind];
    const rate = modelRate(kind, rates, today);
    if (rate?.dated) dated = true;
    if (conversational && rate?.minute === undefined) incomplete = true;
    const models = catalog[kind]?.[provider];
    const installed = Array.isArray(models) && models.find(item => item.id === model);
    if (conversational && kind === "speech_to_text" && !installed) incomplete = true;
    const label = installed && installed.name;
    const row: PriceRow = rows.get(id) ?? {
      id, kind, provider: Object.hasOwn(names, provider) ? names[provider] : provider,
      model: label || "Unknown", savedId: !label && model ? model : undefined,
      agents: [], rate: rate?.text, schedule: rate?.schedule,
    };
    if (agent === null) row.entireCall = true;
    else row.agents.push(agent);
    rows.set(id, row);
    return rate;
  }

  // Each end represents one complete agent configuration plus the same caller stream.
  const caller = recognizer || requirement === "Required" ? addModel("speech_to_text", recognizer, null) : undefined;
  const totals: { name: string; minute: number }[] = [];
  let recurring = false;
  for (const { key, name } of agents) {
    const participant = source.participants[key];
    if (participant.type !== "agent") continue;
    const selection = (kind: CatalogCapability) => participant.capabilities?.[kind] ?? defaults?.[kind];
    const speech = agentModelMode(source, key) === "speech_to_speech";
    const charges: (ModelRate | undefined)[] = [caller];
    let needsLlm: boolean | undefined = true;
    if (speech) {
      const selected = selection("speech_to_speech");
      charges.push(addModel("speech_to_speech", selected, name));
      const models = selected && catalog.speech_to_speech?.[selected.provider];
      const model = Array.isArray(models) ? models.find(m => m.id === selected?.model) : undefined;
      needsLlm = model?.requires_llm;
      if (needsLlm === undefined || model?.requires_output_stt === undefined) incomplete = true;
      if (model?.requires_output_stt && (participant.inherit_speech_to_text || participant.capabilities?.speech_to_text)) {
        const recognizer = participant.inherit_speech_to_text ? defaults?.speech_to_text : participant.capabilities?.speech_to_text;
        charges.push(addModel("speech_to_text", recognizer, name));
      }
    }
    if (needsLlm) {
      charges.push(addModel("llm", selection("llm"), name));
    }
    if (!speech) {
      charges.push(addModel("text_to_speech", selection("text_to_speech"), name));
    }
    if (Object.values(participant.guardrails ?? {}).some(questions => questions.length)) {
      charges.push(addModel("decisions", defaults?.decisions, name));
    }
    totals.push({ name, minute: charges.reduce((sum, rate) => sum + (rate?.minute ?? 0), 0) });
    // Combine prices for the same period only. Independent peaks may never coincide.
    const periods = new Set(charges.flatMap(rate => rate?.recurring ? [rate.recurring.key] : []));
    if (periods.size > 1) incomplete = true;
    if (periods.size === 1) {
      recurring = true;
      totals.push({ name, minute: charges.reduce((sum, rate) => sum + (rate?.recurring?.minute ?? rate?.minute ?? 0), 0) });
    }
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
  let explanation = !providers || Object.keys(providers).length === 0
    ? "Model prices are not available yet."
    : "We don’t have enough pricing or usage details to estimate a minute.";
  if (!incomplete && low && high) {
    const same = minuteAmount(low.minute) === minuteAmount(high.minute);
    range = (same ? minuteAmount(low.minute) : minuteAmount(low.minute) + " - " + minuteAmount(high.minute)) + "/min";
    // With tied agents a single schedule can explain both ends of the range.
    const cheapest = new Set(totals.filter(t => t.minute === low.minute).map(t => t.name));
    const timeOnly = recurring && totals.some(t => t.minute === high.minute && cheapest.has(t.name));
    explanation = same ? "Estimated for one minute of conversation." :
      timeOnly ? "The estimate includes recurring price changes." :
      "Lower when " + low.name + " speaks most, higher when " + high.name + " does.";
  }
  return {
    range, explanation, asOf: pricing?.as_of, recurring, dated,
    groups: Object.entries(groups).flatMap(([kind, label]) => {
      const models = [...rows.values()].filter(row => row.kind === kind);
      return models.length ? [{ label, models }] : [];
    }),
  };
}

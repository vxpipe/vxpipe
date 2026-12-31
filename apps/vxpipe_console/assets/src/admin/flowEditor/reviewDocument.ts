import { dialerDocument } from "./dialerFixtures";

const costScenarios = [
  "cost", "peak", "dated", "effective", "monthly", "variable", "partial", "noSpeechPrices", "noPrices", "unknown", "free",
] as const;
export type ReviewScenario = typeof costScenarios[number] | "overview" | "editor" | "optional" | "missing" | "loading" | "failure" | "readonly" | "live" | "rejection" | "recording";

export function isCostScenario(scenario?: ReviewScenario) {
  return costScenarios.some(name => name === scenario);
}

export function reviewDocument(scenario: ReviewScenario) {
  const document = dialerDocument("telnyx");
  const { source } = document;
  const optional = scenario === "optional" || scenario === "free";
  document.readOnly = scenario === "readonly";
  source.defaults!.capabilities = {
    ...source.defaults!.capabilities,
    speech_to_text: { provider: "deepgram", model: "flux-general-en" },
    text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "hannah" } },
    speech_to_speech: { provider: "fish_audio", model: "realtime-1-mini" },
  };
  const intake = source.participants.intake;
  const billing = source.participants.billing;
  if (scenario === "peak") source.defaults!.capabilities.llm = { provider: "deepseek", model: "deepseek-flash" };
  if (intake.type === "agent" && billing.type === "agent") {
    intake.model_type = "speech_to_speech";
    if (scenario === "recording") source.media_policy = { record_audio: true };
    if (optional) {
      billing.model_type = "speech_to_speech";
    } else {
      billing.guardrails = { before_turn: [{ question: "Is the caller asking about their own invoice?", required_answer: "yes" }] };
      source.defaults!.capabilities!.decisions = { provider: "jev", model: "jev-1.14.0" };
      intake.transfers = ["billing", "scheduling", "support"];
      const voice = { provider: "elevenlabs", model: "eleven_flash_v2_5", options: { voice: "JBFqnCBsd6RMkjVDRZzb" } };
      source.participants.scheduling = {
        type: "agent", name: "Scheduling", prompt: "Help the caller schedule an appointment. Confirm the date, time and location before completing the booking.",
        capabilities: { llm: { provider: "openai", model: scenario === "unknown" ? "retired/scheduler-v1" : "gpt-5" }, text_to_speech: voice },
      };
      source.participants.support = {
        type: "agent", name: "Support", prompt: "Answer questions about appointments. Ask the caller which location they are visiting and confirm any next steps.",
        capabilities: { text_to_speech: voice },
      };
      if (scenario === "missing") {
        delete source.defaults!.capabilities!.speech_to_text;
        return document;
      }
      if (isCostScenario(scenario) || ["live", "rejection", "recording"].includes(scenario)) return document;
      billing.transfers = ["desk"];
      source.transfer_policy = { attempt_timeout_ms: 10000 };
      source.media_policy = { record_audio: true };
      source.participants.desk = {
        type: "human", name: "Front desk", while_present: { record_audio: false },
        connection: { mode: "dial", admission: "transfer", service: "telnyx", number: "+15550003000", ring_timeout_ms: 20000 },
      };
    }
  }
  return document;
}

import type { ModelDescriptor } from "../modelCatalog";

export type RecognitionModels = Record<string, ModelDescriptor[]>;
export function agentRecognizers(providers: RecognitionModels, streaming: boolean) {
  const eligible: RecognitionModels = {};
  for (const [provider, models] of Object.entries(providers)) {
    const choices = models.filter(model => model.supports_agent_transcription &&
      (!streaming || model.supports_streaming_agent_transcription));
    if (choices.length) eligible[provider] = choices.some(model => model.default) ? choices
      : choices.map((model, index) => ({ ...model, default: index === 0 }));
  }
  return eligible;
}

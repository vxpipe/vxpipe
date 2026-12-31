import { modelCatalogFixture } from "../modelCatalogFixtures";
import { modelPrices } from "./modelPrices";
import type { PriceCatalog } from "./priceCatalog";
import type { ReviewScenario } from "./reviewDocument";
import pricing from "./reviewPricing.json";
import type { FlowSource } from "./types";

function examplePrices(scenario?: ReviewScenario): PriceCatalog {
  const { providers } = pricing;
  switch (scenario) {
    case "noPrices":
      return { schema_version: 1, currency: "USD", providers: {} };
    case "partial":
      return { ...pricing, providers: {
        ...providers, elevenlabs: { models: {} },
        jev: { models: { "jev-1.14.0": { decisions: { input_per_million_tokens: 0.042 } } } },
      } };
    case "noSpeechPrices":
      return { ...pricing, providers: { google: providers.google, openai: providers.openai, jev: providers.jev } };
    case "free":
      return { ...pricing, providers: {
        deepgram: { models: { "flux-general-en": { speech_to_text: { per_minute: 0 } } } },
        fish_audio: { models: { "realtime-1-mini": { speech_to_speech: { per_minute: 0 } } } },
      } };
    default:
      return pricing;
  }
}

export function previewCost(source: FlowSource, scenario?: ReviewScenario) {
  const cost = modelPrices(source, modelCatalogFixture, examplePrices(scenario));
  return { ...cost, illustrative: !!cost.asOf };
}

import { modelCatalogFixture } from "../modelCatalogFixtures";
import { modelPrices } from "./modelPrices";
import type { PriceCatalog } from "./priceCatalog";
import type { ReviewScenario } from "./reviewDocument";
import pricing from "./reviewPricing.json";
import type { FlowSource } from "./types";

function examplePrices(scenario?: ReviewScenario): PriceCatalog {
  const { providers } = pricing;
  const pair = (input: number, output: number) => ({ input_per_million_tokens: input, output_per_million_tokens: output });
  switch (scenario) {
    case "peak":
      return { ...pricing, providers: {
        ...providers, deepseek: { models: { "deepseek-flash": { llm: {
          ...pair(0.15, 0.60),
          schedule: {
            period: {
              weekdays: ["mon", "tue", "wed", "thu", "fri"],
              hours: [["01:00", "04:00"], ["06:00", "10:00"]],
              except_holiday: "CN",
            },
            rates: pair(0.30, 1.20),
          },
        } } } },
      } };
    case "effective":
    case "dated":
      return { ...pricing, as_of: scenario === "effective" ? "2027-01-01" : pricing.as_of, providers: {
        ...providers,
        google: { models: { "gemini-2.5-flash": { llm: {
          ...pair(1.50, 7.50), schedule: { period: { until: "2027-01-01" }, rates: pair(0.75, 3.75) },
        } } } },
        jev: { models: { "jev-1.14.0": { decisions: {
          ...pair(0.021, 0), schedule: { period: { from: "2027-01-01" }, rates: pair(0.042, 0) },
        } } } },
      } };
    case "monthly":
    case "variable":
      return { ...pricing, providers: {
        ...providers, google: { models: { "gemini-2.5-flash": { llm: {
          ...pair(2, 8), schedule: scenario === "variable" ? "variable" :
            { period: { month_days: [1, 15] }, rates: pair(4, 16) },
        } } } },
      } };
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
  const prices = examplePrices(scenario);
  const cost = modelPrices(source, modelCatalogFixture, prices, prices.as_of);
  return { ...cost, illustrative: !!cost.asOf };
}

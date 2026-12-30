import { modelCatalogFixture } from "../modelCatalogFixtures";
import { modelPrices } from "./modelPrices";
import pricing from "./reviewPricing.json";
import type { FlowSource } from "./types";

export function previewCost(source: FlowSource, partial = false) {
  const snapshot = partial ? { ...pricing, providers: { ...pricing.providers, elevenlabs: { models: {} } } } : pricing;
  return { ...modelPrices(source, modelCatalogFixture, snapshot), illustrative: true };
}

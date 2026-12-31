import { catalogCapabilities, type CatalogCapability } from "../modelCatalog";
import type { Rates } from "./modelRate";
import { record } from "./validationFields";

type Capabilities = Partial<Record<CatalogCapability, Rates>>;
type Provider = { models: Record<string, Capabilities> };
export type PriceCatalog = {
  schema_version: number;
  currency: string;
  providers: Record<string, Provider>;
  as_of?: string;
};

function validRates(value: unknown): value is Rates {
  return record(value) && Object.values(value).every(rate => typeof rate === "number" && Number.isFinite(rate) && rate >= 0);
}

// Pricing is optional lookup data. A bad row must never reject a usable draft.
export function parsePriceCatalog(value: unknown): PriceCatalog | undefined {
  if (!record(value) || value.schema_version !== 1 || value.currency !== "USD" || !record(value.providers)) return;
  const providers: PriceCatalog["providers"] = Object.create(null);
  for (const [provider, entry] of Object.entries(value.providers)) {
    if (!record(entry) || !record(entry.models)) continue;
    const models: Provider["models"] = Object.create(null);
    for (const [id, model] of Object.entries(entry.models)) {
      if (!record(model)) continue;
      const capabilities: Capabilities = {};
      for (const kind of catalogCapabilities) {
        const rate = model[kind];
        if (validRates(rate)) capabilities[kind] = rate;
      }
      if (Object.keys(capabilities).length) models[id] = capabilities;
    }
    if (Object.keys(models).length) providers[provider] = { models };
  }
  return { schema_version: 1, currency: "USD", providers };
}

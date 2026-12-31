import { catalogCapabilities, type CatalogCapability } from "../modelCatalog";
import type { Rates } from "./modelRate";
import type { PricePeriod, TokenPrices } from "./priceSchedule";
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

function validTokens(value: unknown): value is TokenPrices {
  return validRates(value) && Object.keys(value).length > 0 &&
    Object.keys(value).every(key => key === "input_per_million_tokens" || key === "output_per_million_tokens");
}

const weekdays = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"];
const clock = (s: unknown): s is string => typeof s === "string" && /^(?:[01]\d|2[0-3]):[0-5]\d$/.test(s);

function validHours(value: unknown): value is string[][] {
  if (!Array.isArray(value) || !value.length) return false;
  let earliest = "00:00";
  for (const pair of value) {
    if (!Array.isArray(pair) || pair.length !== 2) return false;
    const [start, end] = pair;
    if (!clock(start) || (!clock(end) && end !== "24:00") || start < earliest || start >= end) return false;
    earliest = end;
  }
  return true;
}

// Build keys in a stable order so equivalent LLM and Decisions windows match.
function parsePeriod(value: unknown): PricePeriod | undefined {
  if (!record(value)) return;
  const keys = Object.keys(value);
  if (keys.length === 1 && (keys[0] === "from" || keys[0] === "until")) {
    const day = value[keys[0]];
    if (typeof day !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(day)) return;
    const date = new Date(day + "T00:00:00Z");
    if (Number.isFinite(date.getTime()) && date.toISOString().slice(0, 10) === day) return { [keys[0]]: day };
    return;
  }

  const period: PricePeriod = {};
  const { weekdays: days, month_days, hours, except_holiday } = value;
  if (Array.isArray(days) && days.length) {
    period.weekdays = weekdays.filter(day => days.includes(day));
    if (period.weekdays.length !== days.length) return;
  }
  if (Array.isArray(month_days) && month_days.length) {
    if (!month_days.every(n => Number.isInteger(n) && n >= 1 && n <= 31)) return;
    period.month_days = [...month_days].sort((a, b) => a - b);
  }
  if (validHours(hours)) period.hours = hours;
  if (!period.weekdays && !period.month_days && !period.hours) return;
  if (typeof except_holiday === "string" && ["CN", "US", "CA"].includes(except_holiday)) period.except_holiday = except_holiday;
  if (keys.length === Object.keys(period).length) return period;
}

function parseRates(kind: CatalogCapability, value: unknown): Rates | undefined {
  if (!record(value)) return;
  if (!Object.hasOwn(value, "schedule")) return validRates(value) ? value : undefined;
  const { schedule, ...base } = value;
  if ((kind !== "llm" && kind !== "decisions") || !validTokens(base)) return;
  if (record(schedule) && Object.keys(schedule).length === 2) {
    const period = parsePeriod(schedule.period);
    const rates = schedule.rates;
    if (period && validTokens(rates) && Object.keys(base).length === Object.keys(rates).length &&
        Object.keys(base).every(unit => Object.hasOwn(rates, unit))) {
      return { ...base, schedule: { period, rates } };
    }
  }
  return { ...base, schedule: "variable" };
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
        const rate = parseRates(kind, model[kind]);
        if (rate) capabilities[kind] = rate;
      }
      if (Object.keys(capabilities).length) models[id] = capabilities;
    }
    if (Object.keys(models).length) providers[provider] = { models };
  }
  return { schema_version: 1, currency: "USD", providers };
}

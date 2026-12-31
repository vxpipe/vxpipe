import type { CatalogCapability } from "../modelCatalog";
import { scheduleDetails, type PriceSchedule, type ScheduleDetails, type TokenPrices } from "./priceSchedule";

export type Rates = TokenPrices & {
  per_minute?: number;
  per_thousand_characters?: number;
  per_request?: number;
  audio_input_per_million_tokens?: number;
  audio_output_per_million_tokens?: number;
  cached_input_per_million_tokens?: number;
  schedule?: PriceSchedule;
};

export type ModelRate = {
  text: string;
  minute?: number;
  schedule?: ScheduleDetails;
  dated?: boolean;
  recurring?: { key: string; minute: number };
};

const usd = (n: number) => n > 0 && n < 1e-8 ? "<$0.00000001" :
  n.toLocaleString("en-US", { style: "currency", currency: "USD", maximumFractionDigits: 8 });

function tokenRate(input?: number, output?: number, prefix = "") {
  const price = (value?: number) => value == null ? "Unknown" : usd(value);
  return price(input) + " " + prefix + "in · " + price(output) + " " + prefix + "out";
}

// Rate visibility and the ability to model a minute are independent. In
// particular, we have no token-to-minute conversion for audio streams.
function flatRate(kind: CatalogCapability, rates: Omit<Rates, "schedule">) {
  if (!Object.values(rates).every(n => Number.isFinite(n) && n >= 0)) return;
  const { per_minute, per_thousand_characters, per_request,
    input_per_million_tokens: input, output_per_million_tokens: output, cached_input_per_million_tokens: cached,
    audio_input_per_million_tokens: audioIn, audio_output_per_million_tokens: audioOut } = rates;
  const labels = [];
  if (per_minute != null) labels.push(usd(per_minute) + " / min");
  if (per_thousand_characters != null) labels.push(usd(per_thousand_characters) + " / 1K characters");
  if (per_request != null) labels.push(usd(per_request) + " / request");
  if (input != null || output != null) labels.push(tokenRate(input, output) + " / 1M tokens");
  if (cached != null) labels.push(usd(cached) + " cached in / 1M tokens");
  if (audioIn != null || audioOut != null) labels.push(tokenRate(audioIn, audioOut, "audio ") + " / 1M tokens");
  if (!labels.length) return;

  const units = Object.keys(rates).length;
  let minute: number | undefined;
  if (units === 1 && (kind === "speech_to_text" || kind === "speech_to_speech")) minute = per_minute;
  if (units === 1 && kind === "text_to_speech" && per_thousand_characters != null) minute = per_thousand_characters * 0.5;
  if (units === 2 && input != null && output != null) {
    if (kind === "llm") minute = (4000 * input + 250 * output) / 1e6;
    if (kind === "decisions") minute = 2 * (120 * input + 12 * output) / 1e6;
  }
  return { text: labels.join(" · "), minute };
}

export function modelRate(kind: CatalogCapability, rates: Rates | undefined, today: string): ModelRate | undefined {
  if (!rates) return;
  const { schedule, ...base } = rates;
  const ordinary = flatRate(kind, base);
  if (!schedule) return ordinary;
  const variable = { text: "Price varies", schedule: { lines: [], timing: ordinary ? "Base rate · " + ordinary.text : "" } };
  if (schedule === "variable" || !ordinary) return variable;

  const { period, rates: other } = schedule;
  const alternate = flatRate(kind, other);
  if (!alternate || "holiday" in period || (period.from && period.until)) return variable;
  const pair = (r: TokenPrices) => tokenRate(r.input_per_million_tokens, r.output_per_million_tokens);
  const change = period.from ?? period.until;
  if (change) {
    const [before, after] = period.from ? [ordinary, alternate] : [alternate, ordinary];
    if (change <= today) return after;
    return { ...before, dated: true, schedule: scheduleDetails(period, pair(base), pair(other)) };
  }

  const peak = (other.input_per_million_tokens ?? 0) >= (base.input_per_million_tokens ?? 0) &&
    (other.output_per_million_tokens ?? 0) >= (base.output_per_million_tokens ?? 0);
  return {
    text: ordinary.text,
    schedule: scheduleDetails(period, pair(base), pair(other), peak),
    minute: alternate.minute === undefined ? undefined : ordinary.minute,
    recurring: alternate.minute === undefined ? undefined : { key: JSON.stringify(period), minute: alternate.minute },
  };
}

// Remove floating-point noise around half cents before formatting the total.
export const minuteAmount = (cost: number) => cost > 0 && cost < 0.005 ? "<$0.01" :
  Number(cost.toPrecision(14)).toLocaleString("en-US", { style: "currency", currency: "USD" });

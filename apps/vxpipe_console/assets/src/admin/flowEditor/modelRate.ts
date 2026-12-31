import type { CatalogCapability } from "../modelCatalog";

export type Rates = Record<string, number>;

const usd = (n: number) => n > 0 && n < 1e-8 ? "<$0.00000001" :
  n.toLocaleString("en-US", { style: "currency", currency: "USD", maximumFractionDigits: 8 });

function tokenRate(input?: number, output?: number, prefix = "") {
  const price = (value?: number) => value == null ? "Unknown" : usd(value);
  return price(input) + " " + prefix + "in · " + price(output) + " " + prefix + "out / 1M tokens";
}

// Rate visibility and the ability to model a minute are independent. In
// particular, we have no token-to-minute conversion for audio streams.
export function modelRate(kind: CatalogCapability, rates?: Rates) {
  if (!rates || !Object.values(rates).every(n => Number.isFinite(n) && n >= 0)) return;
  const { per_minute, per_thousand_characters, per_request,
    input_per_million_tokens: input, output_per_million_tokens: output, cached_input_per_million_tokens: cached,
    audio_input_per_million_tokens: audioIn, audio_output_per_million_tokens: audioOut } = rates;
  const labels = [];
  if (per_minute != null) labels.push(usd(per_minute) + " / min");
  if (per_thousand_characters != null) labels.push(usd(per_thousand_characters) + " / 1K characters");
  if (per_request != null) labels.push(usd(per_request) + " / request");
  if (input != null || output != null) labels.push(tokenRate(input, output));
  if (cached != null) labels.push(usd(cached) + " cached in / 1M tokens");
  if (audioIn != null || audioOut != null) labels.push(tokenRate(audioIn, audioOut, "audio "));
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

// Remove floating-point noise around half cents before formatting the total.
export const minuteAmount = (cost: number) => cost > 0 && cost < 0.005 ? "<$0.01" :
  Number(cost.toPrecision(14)).toLocaleString("en-US", { style: "currency", currency: "USD" });

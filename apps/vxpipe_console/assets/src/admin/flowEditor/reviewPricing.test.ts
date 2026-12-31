import { expect, test } from "vitest";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { reviewDocument } from "./reviewDocument";
import { modelPrices } from "./modelPrices";
import { parsePriceCatalog } from "./priceCatalog";
import pricing from "./reviewPricing.json";

const catalog = modelCatalogFixture;

test("no public rates means a model inventory without an estimate, even with Storybook fixtures present", () => {
  const { source } = reviewDocument("cost");
  for (const snapshot of [undefined, parsePriceCatalog({ schema_version: 1, currency: "USD", providers: {} })]) {
    const estimate = modelPrices(source, catalog, snapshot);
    expect(estimate.range).toBeUndefined();
    expect(estimate.explanation).toBe("Model prices are not available yet.");
    expect(estimate.groups).toHaveLength(5);
    expect(estimate.groups.flatMap(group => group.models).every(row => !row.rate)).toBe(true);
  }
});

test("available rates with an incomplete estimate keep the more specific explanation", () => {
  const { source } = reviewDocument("cost");
  const snapshot = parsePriceCatalog({ ...pricing, providers: { google: pricing.providers.google } });
  expect(modelPrices(source, catalog, snapshot).explanation)
    .toBe("We don’t have enough pricing or usage details to estimate a minute.");
});

test("exact model IDs, an explicit zero and unsupported rates are distinct", () => {
  const { source } = reviewDocument("optional");
  const speech = source.defaults!.capabilities!.speech_to_speech!;
  speech.model = "account/model";
  const custom = structuredClone(catalog);
  custom.speech_to_speech!.fish_audio[0].id = speech.model;
  const snapshot = (rates: Record<string, number>) => ({ ...pricing, providers: {
    ...pricing.providers, fish_audio: { models: { "account/model": { speech_to_speech: rates } } },
  } });
  expect(modelPrices(source, custom, snapshot({ per_minute: 0 })).range).toBe("$0.01/min");
  expect(modelPrices(source, custom, snapshot({ unsupported: 1 })).range).toBeUndefined();
  expect(modelPrices(source, custom, snapshot({ per_minute: -1 })).range).toBeUndefined();
});

test("a separate speech LLM contributes only when the effective speech model needs it", () => {
  const { source } = reviewDocument("optional");
  source.defaults!.capabilities!.speech_to_speech!.model = "live-3";
  const estimate = modelPrices(source, catalog, pricing);
  expect(estimate.groups.flatMap(g => g.models).find(row => row.kind === "llm")?.agents).toEqual(["Reception", "Billing"]);
  expect(estimate.range).toBe("$0.20/min");
});

test("the bounds come from whole agents even when the cheapest voice uses the most expensive LLM", () => {
  const { source } = reviewDocument("cost");
  const changes = structuredClone(pricing);
  changes.providers.deepgram.models.flux.text_to_speech.per_thousand_characters = 0.60;
  // Billing uses $0.30 of voice, $0.01 of STT, $0.01 of LLM and a fraction of a cent for Decisions.
  expect(modelPrices(source, catalog, changes).range).toBe("$0.22 - $0.32/min");
});

test("speech turn control or a required caller stream needs STT even on a speech-only flow", () => {
  const { source } = reviewDocument("optional");
  delete source.defaults!.capabilities!.speech_to_text;
  const speech = source.defaults!.capabilities!.speech_to_speech!;
  for (const turn_control of ["external", "hybrid"]) {
    speech.options = { turn_control };
    expect(modelPrices(source, catalog, pricing).range).toBeUndefined();
  }
  delete speech.options;
  const required = structuredClone(catalog);
  required.speech_to_speech!.fish_audio[0].requires_input_stt = true;
  expect(modelPrices(source, required, pricing).range).toBeUndefined();
  expect(modelPrices(source, catalog, pricing).range).toBe("$0.21/min");
});

test("an unknown speech LLM requirement keeps priced rows but suppresses the estimate", () => {
  const { source } = reviewDocument("optional");
  source.defaults!.capabilities!.speech_to_speech!.model = "live-3";
  delete source.defaults!.capabilities!.llm;
  const estimate = modelPrices(source, { ...catalog, speech_to_speech: {} }, pricing);
  expect(estimate.groups.flatMap(g => g.models).find(row => row.kind === "speech_to_speech")?.rate).toBe("$0.18 / min");
  expect(estimate.range).toBeUndefined();
});

test("the two Decisions requests never substitute for unknown speech request usage", () => {
  const { source } = reviewDocument("optional");
  const provider = { models: { "realtime-1-mini": { speech_to_speech: { per_request: 1 } } } };
  const estimate = modelPrices(source, catalog, { ...pricing, providers: { ...pricing.providers, fish_audio: provider } });
  expect(estimate.groups.flatMap(g => g.models).find(row => row.kind === "speech_to_speech")?.rate).toBe("$1.00 / request");
  expect(estimate.range).toBeUndefined();
});

test("Entry speech, staff briefings and staff recognizers are visible separately from the conversation minute", () => {
  const { source } = reviewDocument("optional");
  source.participants.__entry__ = { type: "entry", opening: { type: "text", text: "Welcome." } };
  source.participants.desk = {
    type: "human", name: "Front desk", connection: { mode: "receive", admission: "transfer", service: "web" },
    capabilities: {
      text_to_speech: { provider: "elevenlabs", model: "eleven_flash_v2_5" },
      speech_to_text: { provider: "morse_code", model: "morse" },
    },
  };
  if (source.participants.billing.type === "agent") source.participants.billing.transfers = ["desk"];
  const estimate = modelPrices(source, catalog, pricing);
  const rows = estimate.groups.flatMap(group => group.models);
  expect(rows.find(row => row.kind === "text_to_speech" && row.provider === "Deepgram")?.agents).toEqual(["Entry"]);
  expect(rows.find(row => row.provider === "ElevenLabs")?.agents).toEqual(["Front desk"]);
  expect(rows.find(row => row.provider === "morse_code")?.agents).toEqual(["Front desk"]);
  expect(estimate.range).toBe("$0.22/min");

  const removed = structuredClone(catalog);
  removed.speech_to_text!.morse_code = [];
  const cached = { ...pricing, providers: { ...pricing.providers, morse_code: {
    models: { morse: { speech_to_text: { per_minute: 0.04 } } },
  } } };
  expect(modelPrices(source, removed, cached).range).toBe("$0.22/min");
});

test("the entire call is a usage scope, even when an agent has that name", () => {
  const { source } = reviewDocument("overview");
  source.participants.intake.name = "Entire call";
  const estimate = modelPrices(source, catalog, pricing);
  const rows = estimate.groups.flatMap(group => group.models);
  expect(rows.filter(row => row.kind === "speech_to_text"))
    .toMatchObject([{ entireCall: true, agents: ["Front desk"] }]);
  const agent = rows.find(row => row.kind === "speech_to_speech");
  expect(agent?.agents).toEqual(["Entire call"]);
  expect(agent?.entireCall).toBeFalsy();
  expect(estimate.range).toBe("$0.20 - $0.25/min");
});

test("the active caller selection wins, with no second charge for an inherited recognizer", () => {
  const { source } = reviewDocument("optional");
  source.participants.caller.capabilities = { speech_to_text: { provider: "morse_code", model: "morse" } };
  const estimate = modelPrices(source, catalog, pricing);
  expect(estimate.groups.flatMap(group => group.models).filter(row => row.kind === "speech_to_text"))
    .toMatchObject([{ provider: "morse_code" }]);
  expect(estimate.range).toBeUndefined();
});

test("price the agent's own played audio and the shared caller separately even with one STT model", () => {
  const { source } = reviewDocument("optional");
  const local = structuredClone(catalog);
  const models = local.speech_to_speech!.fish_audio;
  models.push({ ...models[0], id: "private-played", requires_output_stt: true });
  const rates = { ...pricing, providers: { ...pricing.providers, fish_audio: { models: {
    ...pricing.providers.fish_audio.models,
    "private-played": { speech_to_speech: { per_minute: 0.18 } },
  } } } };
  const intake = source.participants.intake;
  intake.capabilities = { speech_to_speech: { provider: "fish_audio", model: "private-played" } };
  // Inheritance is explicit and pays for a second recognition stream.
  expect(modelPrices(source, local, rates).range).toBe("$0.19 - $0.22/min");
  if (intake.type !== "agent") throw Error("missing intake");
  intake.inherit_speech_to_text = true;
  expect(modelPrices(source, local, rates).range).toBe("$0.20 - $0.22/min");
  delete intake.inherit_speech_to_text;

  const stt = source.defaults!.capabilities!.speech_to_text!;
  intake.capabilities.speech_to_text = stt;
  source.participants.billing.capabilities = { speech_to_text: stt };
  const estimate = modelPrices(source, local, rates);
  // Reception is $0.18 + $0.01 caller + $0.01 output. Billing has native output.
  expect(estimate.range).toBe("$0.20 - $0.22/min");
  expect(estimate.groups.flatMap(group => group.models).filter(row => row.kind === "speech_to_text"))
    .toMatchObject([{ entireCall: true, agents: ["Reception"] }]);
  delete source.defaults!.capabilities!.speech_to_text;
  expect(modelPrices(source, local, rates).range).toBe("$0.19 - $0.21/min");
  intake.capabilities.speech_to_text = { provider: "morse_code", model: "morse" };
  expect(modelPrices(source, local, rates).range).toBeUndefined();
});

test("two agents sharing a recognizer each use one output stream in their own minute", () => {
  const { source } = reviewDocument("optional");
  const shared = structuredClone(catalog);
  shared.speech_to_speech!.fish_audio[0].requires_output_stt = true;
  const stt = source.defaults!.capabilities!.speech_to_text!;
  for (const key of ["intake", "billing"]) source.participants[key].capabilities = { speech_to_text: stt };
  const estimate = modelPrices(source, shared, pricing);
  expect(estimate.range).toBe("$0.23/min");
  expect(estimate.groups.flatMap(group => group.models).filter(row => row.kind === "speech_to_text"))
    .toMatchObject([{ entireCall: true, agents: ["Reception", "Billing"] }]);

  // A stale price does not make a removed output model selectable.
  shared.speech_to_text!.deepgram = [];
  delete source.defaults!.capabilities!.speech_to_text;
  const missing = modelPrices(source, shared, pricing);
  expect(missing.range).toBeUndefined();
  expect(missing.groups.flatMap(group => group.models).find(row => row.kind === "speech_to_speech")?.rate)
    .toBe("$0.21 / min");
});

test("the caller and output recognizers use their respective prices", () => {
  const { source } = reviewDocument("optional");
  const mixed = structuredClone(catalog);
  mixed.speech_to_speech!.fish_audio[0].requires_output_stt = true;
  const rates = { ...pricing, providers: { ...pricing.providers, morse_code: {
    models: { morse: { speech_to_text: { per_minute: 0.04 } } },
  } } };
  for (const key of ["intake", "billing"]) {
    source.participants[key].capabilities = { speech_to_text: { provider: "morse_code", model: "morse" } };
  }
  expect(modelPrices(source, mixed, rates).range).toBe("$0.26/min");
  mixed.speech_to_text!.deepgram = [];
  expect(modelPrices(source, mixed, rates).range).toBeUndefined();
  mixed.speech_to_speech!.fish_audio[0].requires_output_stt = false;
  expect(modelPrices(source, mixed, rates).range).toBeUndefined();
});

test("incomplete agent output requirements cannot produce a complete minute estimate", () => {
  const { source } = reviewDocument("optional");
  const partial = structuredClone(catalog);
  delete partial.speech_to_speech!.fish_audio[0].requires_output_stt;
  expect(modelPrices(source, partial, pricing).range).toBeUndefined();
});

test("prices two illustrative Decisions checks by input and output tokens for the agent using them", () => {
  const { source } = reviewDocument("cost");
  const withDecision = (rates: Record<string, number>) => modelPrices(source, catalog, {
    ...pricing, providers: { ...pricing.providers, jev: { models: { "jev-1.14.0": { decisions: rates } } } },
  });
  const result = withDecision({ input_per_million_tokens: 1000, output_per_million_tokens: 5000 });
  // Billing uses $0.195 of speech and LLM plus $0.24 of input and $0.12 of output.
  expect(result.range).toBe("$0.22 - $0.56/min");
  expect(result.explanation).toContain("higher when Billing");
  const missing = withDecision({ input_per_million_tokens: 0.042 });
  expect(missing.range).toBeUndefined();
  expect(missing.groups.flatMap(group => group.models).find(row => row.kind === "decisions")?.rate)
    .toBe("$0.042 in · Unknown out / 1M tokens");
  expect(withDecision({ per_request: 1 }).range).toBeUndefined();
});

test("a tiny positive price is never displayed as a free rate", () => {
  const { source } = reviewDocument("optional");
  const rates = structuredClone(pricing);
  rates.providers.deepgram.models["flux-general-en"].speech_to_text.per_minute = 0.00001;
  rates.providers.fish_audio.models["realtime-1-mini"].speech_to_speech.per_minute = 0;
  const result = modelPrices(source, catalog, rates);
  expect(result.groups.flatMap(group => group.models).find(row => row.kind === "speech_to_text")?.rate)
    .toBe("$0.00001 / min");
  expect(result.range).toBe("<$0.01/min");
});

test("speech prices may use audio tokens or several units without a minute assumption", () => {
  const { source } = reviewDocument("optional");
  const rates = { per_minute: 0.02, audio_input_per_million_tokens: 3, audio_output_per_million_tokens: 12 };
  const provider = { models: { "realtime-1-mini": { speech_to_speech: rates } } };
  const estimate = modelPrices(source, catalog, { ...pricing, providers: { ...pricing.providers, fish_audio: provider } });
  const speech = estimate.groups.flatMap(group => group.models).find(row => row.kind === "speech_to_speech");
  expect(speech?.rate).toContain("$0.02 / min");
  expect(speech?.rate).toContain("$3.00 audio in");
  expect(speech?.rate).toContain("$12.00 audio out / 1M tokens");
  expect(estimate.explanation).toBe("We don’t have enough pricing or usage details to estimate a minute.");
  expect(estimate.range).toBeUndefined();
});

function scheduledSpeechAgent(period: object, today?: string) {
  const { source } = reviewDocument("optional");
  source.defaults!.capabilities!.speech_to_speech!.model = "live-3";
  const llm = {
    input_per_million_tokens: 10, output_per_million_tokens: 0,
    schedule: { period, rates: { input_per_million_tokens: 0, output_per_million_tokens: 320 } },
  };
  return modelPrices(source, catalog, {
    ...pricing, providers: { ...pricing.providers, google: { models: { "gemini-2.5-flash": { llm } } } },
  }, today);
}

test("both price periods include the caller stream and the agent's own speech recognition", () => {
  const { source } = reviewDocument("optional");
  const shared = structuredClone(catalog);
  const capabilities = source.defaults!.capabilities!;
  capabilities.speech_to_speech!.model = "live-3";
  shared.speech_to_speech!.fish_audio.find(model => model.id === "live-3")!.requires_output_stt = true;
  for (const key of ["intake", "billing"]) {
    source.participants[key].capabilities = { speech_to_text: capabilities.speech_to_text! };
  }
  const llm = {
    input_per_million_tokens: 10, output_per_million_tokens: 0,
    schedule: { period: { hours: [["01:00", "15:00"]] }, rates: { input_per_million_tokens: 0, output_per_million_tokens: 320 } },
  };
  const estimate = modelPrices(source, shared, {
    ...pricing, providers: { ...pricing.providers, google: { models: { "gemini-2.5-flash": { llm } } } },
  });
  // $0.18 speech + $0.01 caller + $0.01 agent + $0.04 or $0.08 for the language model.
  expect(estimate.range).toBe("$0.24 - $0.28/min");
});

test("each price period uses its own pair of input and output rates for the same agent", () => {
  // $0.19 of speech plus either $0.04 input or $0.08 output. Never both or neither.
  const result = scheduledSpeechAgent({ hours: [["01:00", "15:00"]] });
  expect(result.range).toBe("$0.23 - $0.27/min");
  expect(result.explanation).toBe("The estimate includes recurring price changes.");
});

test("a dated change switches at UTC midnight even if the cached price document is unchanged", () => {
  expect(scheduledSpeechAgent({ from: "2027-01-01" }, "2026-12-31").range).toBe("$0.23/min");
  expect(scheduledSpeechAgent({ from: "2027-01-01" }, "2027-01-01").range).toBe("$0.27/min");
  expect(scheduledSpeechAgent({ until: "2027-01-01" }, "2026-12-31").range).toBe("$0.27/min");
  expect(scheduledSpeechAgent({ until: "2027-01-01" }, "2027-01-01").range).toBe("$0.23/min");
});

test.each([
  [{ from: "2027-01-01" }, "$0.00 in · $320.00 out / 1M tokens"],
  [{ until: "2027-01-01" }, "$10.00 in · $0.00 out / 1M tokens"],
] as const)("only a pending change shows two rates for %o", (period, current) => {
  expect(scheduledSpeechAgent(period, "2026-12-31").dated).toBe(true);
  for (const date of ["2027-01-01", "2027-02-01"]) {
    const cost = scheduledSpeechAgent(period, date);
    const llm = cost.groups.flatMap(group => group.models).find(row => row.kind === "llm");
    expect(llm?.rate).toBe(current);
    expect(llm?.schedule).toBeUndefined();
    expect(cost.dated).toBe(false);
  }
});

test("a later pending change keeps the explanation after the first change", () => {
  const { source } = reviewDocument("cost");
  const pair = { input_per_million_tokens: 10, output_per_million_tokens: 0 };
  const changed = (from: string) => ({
    ...pair, schedule: { period: { from }, rates: { ...pair, input_per_million_tokens: 20 } },
  });
  const result = modelPrices(source, catalog, { ...pricing, providers: {
    ...pricing.providers,
    google: { models: { "gemini-2.5-flash": { llm: changed("2027-02-01") } } },
    jev: { models: { "jev-1.14.0": { decisions: changed("2027-01-01") } } },
  } }, "2027-01-01");
  expect(result.dated).toBe(true);
  expect(result.groups.flatMap(group => group.models).filter(row => row.schedule).map(row => row.kind)).toEqual(["llm"]);
});

test.each([{ holiday: "CN" }, { from: "2027-01-01", until: "2027-02-01" }])(
  "an unsupported time rule %o stays variable", period => {
    const result = scheduledSpeechAgent(period, "2027-01-10");
    expect(result.groups.flatMap(group => group.models).find(row => row.kind === "llm")?.rate).toBe("Price varies");
    expect(result.range).toBeUndefined();
    expect(result.dated).toBe(false);
  },
);

test("uses a common period for two scheduled services and avoids combining unrelated schedules", () => {
  const { source } = reviewDocument("cost");
  const period = { hours: [["01:00", "15:00"]] };
  const llm = {
    input_per_million_tokens: 10, output_per_million_tokens: 0,
    schedule: { period, rates: { input_per_million_tokens: 20, output_per_million_tokens: 0 } },
  };
  const decisions = {
    input_per_million_tokens: 0, output_per_million_tokens: 5000,
    schedule: { period, rates: { input_per_million_tokens: 0, output_per_million_tokens: 0 } },
  };
  const snapshot = { ...pricing, providers: {
    ...pricing.providers, google: { models: { "gemini-2.5-flash": { llm } } },
    jev: { models: { "jev-1.14.0": { decisions } } },
  } };
  // Billing can cost $0.345 or $0.265. Its two higher rates never apply together.
  expect(modelPrices(source, catalog, snapshot).range).toBe("$0.22 - $0.35/min");
  decisions.schedule.period = { hours: [["13:00", "18:00"]] };
  expect(modelPrices(source, catalog, snapshot).range).toBeUndefined();
});

test("keeps price periods through lookups and confines unreadable schedules to their own rows", () => {
  const tokens = { input_per_million_tokens: 0.15, output_per_million_tokens: 0.60 };
  const rates = { input_per_million_tokens: 0.30, output_per_million_tokens: 1.20 };
  const period = { weekdays: ["mon", "fri"], hours: [["01:00", "04:00"], ["06:00", "10:00"]], except_holiday: "CN" };
  const scheduled = { ...tokens, schedule: { period, rates } };
  const variable = { ...tokens, schedule: "variable" };
  const dated = { ...tokens, schedule: { period: { from: "2027-01-01" }, rates } };
  const monthly = { ...tokens, schedule: { period: { month_days: [1, 15] }, rates } };
  const invalid = [
    null, {}, { period, rates: { per_minute: 1 } }, { period, rates: { ...rates, input_per_million_tokens: -1 } },
    { period: { from: "2027-02-29" }, rates }, { period: { from: "2027-01-01", until: "2027-01-02" }, rates },
    { period: { ...period, except_holiday: "xxx" }, rates }, { period: { weekdays: ["noday"] }, rates },
    { period: { hours: [["25:00", "26:00"]] }, rates }, { period: { hours: [null] }, rates },
    { period: { holiday: "CN" }, rates }, { period: { month_days: [32] }, rates }, { period: {}, rates },
    { period: { weekdays: ["mon"], from: "2027-01-01" }, rates }, { period, rates, unknown: true },
    { period: { hours: [["01:00", "10:00"], ["09:00", "14:00"]] }, rates },
    { period: { hours: [["02:00", "01:00"]] }, rates }, { period: { weekdays: [] }, rates },
    { period, rates: { input_per_million_tokens: 1 } }, { period, rates: { ...rates, unknown: 5 } },
  ];
  const models = {
    ordinary: { llm: tokens }, "org/model": { llm: scheduled }, pending: { decisions: dated },
    variable: { llm: variable }, monthly: { llm: monthly },
  };
  const parsed = parsePriceCatalog({ schema_version: 1, currency: "USD", providers: {
    test: { models: {
      ...models, mislabelled: { speech_to_text: scheduled },
      ...Object.fromEntries(invalid.map((schedule, i) => [i, { llm: { ...tokens, schedule } }])),
    } },
  } });
  expect(parsed?.providers.test.models).toMatchObject(models);
  expect(parsed?.providers.test.models.mislabelled).toBeUndefined();
  invalid.forEach((_, i) => expect(parsed?.providers.test.models[i].llm).toEqual(variable));
});

test("the order of JSON fields cannot split a shared price period across LLM and Decisions", () => {
  const { source } = reviewDocument("cost");
  const weekdays = ["mon", "fri"], hours = [["08:00", "24:00"]];
  const tokens = { input_per_million_tokens: 2, output_per_million_tokens: 8 };
  const rates = { input_per_million_tokens: 4, output_per_million_tokens: 16 };
  const snapshot = parsePriceCatalog({ ...pricing, providers: {
    ...pricing.providers,
    google: { models: { "gemini-2.5-flash": { llm: { ...tokens, schedule: { period: { hours, weekdays }, rates } } } } },
    jev: { models: { "jev-1.14.0": { decisions: { ...tokens, schedule: { period: { weekdays, hours }, rates } } } } },
  } });
  const estimate = modelPrices(source, catalog, snapshot);
  expect(estimate.recurring).toBe(true);
  expect(estimate.range).toBe("$0.20 - $0.25/min");
});

import { expect, test } from "vitest";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { reviewDocument } from "./reviewDocument";
import { modelPrices } from "./modelPrices";
import pricing from "./reviewPricing.json";

const catalog = modelCatalogFixture;

test("no public rates means a model inventory without an estimate, even with Storybook fixtures present", () => {
  const { source } = reviewDocument("cost");
  for (const snapshot of [undefined, { schema_version: 1, currency: "USD", providers: {} }]) {
    const estimate = modelPrices(source, catalog, snapshot);
    expect(estimate.range).toBeUndefined();
    expect(estimate.groups).toHaveLength(5);
    expect(estimate.groups.flatMap(group => group.models).every(row => !row.rate)).toBe(true);
  }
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
  expect(modelPrices(source, catalog, changes).range).toBe("$0.22–$0.32/min");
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
  // No agent selection. The caller default cannot satisfy the output requirement.
  expect(modelPrices(source, local, rates).range).toBeUndefined();

  const stt = source.defaults!.capabilities!.speech_to_text!;
  intake.capabilities.speech_to_text = stt;
  source.participants.billing.capabilities = { speech_to_text: stt };
  const estimate = modelPrices(source, local, rates);
  // Reception is $0.18 + $0.01 caller + $0.01 output. Billing has native output.
  expect(estimate.range).toBe("$0.20–$0.22/min");
  expect(estimate.groups.flatMap(group => group.models).filter(row => row.kind === "speech_to_text"))
    .toMatchObject([{ agents: ["Entire call", "Reception"] }]);
  delete source.defaults!.capabilities!.speech_to_text;
  expect(modelPrices(source, local, rates).range).toBe("$0.19–$0.21/min");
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
    .toMatchObject([{ agents: ["Entire call", "Reception", "Billing"] }]);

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
  expect(result.range).toBe("$0.22–$0.56/min");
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

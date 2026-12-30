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
  expect(modelPrices(source, catalog, changes).range).toBe("$0.22–$0.33/min");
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
});

test("the active caller selection wins, with no second charge for an inherited recognizer", () => {
  const { source } = reviewDocument("optional");
  source.participants.caller.capabilities = { speech_to_text: { provider: "morse_code", model: "morse" } };
  const estimate = modelPrices(source, catalog, pricing);
  expect(estimate.groups.flatMap(group => group.models).filter(row => row.kind === "speech_to_text"))
    .toMatchObject([{ provider: "morse_code" }]);
  expect(estimate.range).toBeUndefined();
});

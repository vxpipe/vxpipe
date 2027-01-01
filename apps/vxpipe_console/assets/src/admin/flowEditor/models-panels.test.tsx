import { ModelCatalogClientContext } from "./model-catalog-context";
import { createModelCatalogClient } from "./model-catalog-client";
import { transcriptSelectionIssues } from "./validationPolicies";
import { hydraCatalog, hydraFixture } from "./hydraFixture";
import { useState } from "react";
import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, expect, test } from "vitest";
import { DefaultsPanel } from "./defaults-panel";
import { AgentModelsPanel } from "./agent-models-panel";
import { editorFixture } from "./editorFixtures";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import type { SourceDocument } from "./types";

afterEach(cleanup);

function DefaultsHarness({ initial = editorFixture, catalog = modelCatalogFixture }: { initial?: SourceDocument; catalog?: typeof modelCatalogFixture }) {
  const [document, onChange] = useState(initial);
  return <><DefaultsPanel document={document} onChange={onChange} catalog={catalog} /><output data-testid="source">{JSON.stringify(document.source)}</output></>;
}

function AgentHarness({ initial = editorFixture, catalog = modelCatalogFixture }: { initial?: SourceDocument; catalog?: typeof modelCatalogFixture }) {
  const [document, onChange] = useState(initial);
  const props = { document, onChange, issues: [], catalog };
  return <><AgentModelsPanel {...props} participantKey="intake" /><output data-testid="source">{JSON.stringify(document.source)}</output></>;
}

const saved = () => JSON.parse(screen.getByTestId("source").textContent!);

function fishAgent() {
  const initial = structuredClone(editorFixture);
  initial.source.defaults = {
    model_type: "speech_to_speech",
    capabilities: {
      speech_to_speech: { provider: "fish_audio", model: "live-3" },
      llm: { provider: "google", model: "gemini-2.5-flash" },
    },
  };
  return initial;
}

test("call settings explain the LLM requirement without adding a second selector", async () => {
  render(<DefaultsHarness initial={fishAgent()} />);
  const speech = within(screen.getByRole("region", { name: "Speech-to-Speech (STS)" }));
  expect(speech.getByText(/uses the LLM above/)).toBeVisible();
  expect(screen.getAllByRole("region", { name: "LLM" })).toHaveLength(1);
  fireEvent.click(speech.getByRole("combobox", { name: "Model" }));
  expect(await screen.findByRole("option", { name: /Live 3.*Requires LLM/ })).toBeVisible();
  fireEvent.click(screen.getByRole("option", { name: "Realtime1-Mini" }));
  expect(speech.queryByText(/uses the LLM above/)).not.toBeInTheDocument();
});

test("call settings point to the missing LLM when Live 3 has no default", () => {
  const initial = fishAgent();
  delete initial.source.defaults!.capabilities!.llm;
  render(<DefaultsHarness initial={initial} />);
  const speech = within(screen.getByRole("region", { name: "Speech-to-Speech (STS)" }));
  expect(speech.getByText(/Choose an LLM above/)).toBeVisible();
});

test("inheriting Live 3 shows the editable call language model once without writing an override", () => {
  const initial = fishAgent();
  render(<AgentHarness initial={initial} />);
  const speech = within(screen.getByRole("region", { name: "Speech to speech" }));
  const note = speech.getByText("This speech model needs a language model too");
  expect(speech.getByRole("combobox", { name: "Model" })).toAppearBefore(note);
  expect(screen.queryByText("This speech model needs a language model for replies.")).not.toBeInTheDocument();
  const llm = within(screen.getByRole("region", { name: "Language model" }));
  expect(llm.getByText(/Inherited from call settings/)).toBeVisible();
  expect(llm.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Google");
  expect(llm.getByRole("combobox", { name: "Model" })).toBeEnabled();
  expect(screen.queryByText("Inactive")).not.toBeInTheDocument();
  expect(screen.queryByRole("region", { name: "Text to speech" })).not.toBeInTheDocument();
  expect(saved()).toEqual(initial.source);
});

test("a Live 3 agent keeps its language model override across a switch to Mini and back", async () => {
  const initial = fishAgent();
  initial.source.defaults!.capabilities!.speech_to_speech!.model = "realtime-1-mini";
  initial.source.participants.intake!.capabilities = {
    speech_to_speech: { provider: "fish_audio", model: "live-3" },
    llm: { provider: "openai", model: "gpt-5", credential_name: "office", provider_options: { temperature: 0.3 } },
    text_to_speech: { provider: "deepgram", model: "flux" },
  };
  render(<AgentHarness initial={initial} />);
  const llm = within(screen.getByRole("region", { name: "Language model" }));
  expect(llm.getByRole("combobox", { name: "Provider" })).toHaveTextContent("OpenAI");
  expect(screen.getAllByText("Inactive")).toHaveLength(1);
  expect(saved()).toEqual(initial.source);
  const speech = within(screen.getByRole("region", { name: "Speech to speech" }));
  fireEvent.click(speech.getByRole("combobox", { name: "Model" }));
  fireEvent.click(await screen.findByRole("option", { name: "Realtime1-Mini" }));
  expect(screen.getAllByText("Inactive")).toHaveLength(2);
  fireEvent.click(speech.getByRole("combobox", { name: "Model" }));
  fireEvent.click(await screen.findByRole("option", { name: /Live 3/ }));
  expect(screen.getAllByText("Inactive")).toHaveLength(1);
  expect(saved().participants.intake.capabilities.llm).toEqual(initial.source.participants.intake!.capabilities!.llm);
  const restored = within(screen.getByRole("region", { name: "Language model" }));
  expect(restored.getByText(/Set for this agent/)).toBeVisible();
  fireEvent.keyDown(restored.getByRole("combobox", { name: "Provider" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: /Google/ }));
  expect(saved().participants.intake.capabilities).not.toHaveProperty("llm");
  expect(restored.getByText(/Inherited from call settings/)).toBeVisible();
});

test("a missing language model has instructions beside the required control", () => {
  const initial = fishAgent();
  delete initial.source.defaults!.capabilities!.llm;
  render(<AgentHarness initial={initial} />);
  const llm = screen.getByRole("region", { name: "Language model" });
  expect(llm).toHaveAccessibleDescription(/Required for replies. Choose a provider and model/);
});

test.each([["fish_audio", "realtime-1-mini"], ["other", "live-3"], ["constructor", "live-3"]])(
  "%s / %s overrides Live 3 without exposing a call language model",
  (provider, model) => {
    const initial = fishAgent();
    initial.source.participants.intake!.capabilities = { speech_to_speech: { provider, model } };
    render(<AgentHarness initial={initial} />);
    expect(screen.queryByRole("region", { name: "Language model" })).not.toBeInTheDocument();
  },
);

test("the catalog determines which speech models need an LLM, including when a descriptor arrives later", () => {
  const initial = fishAgent();
  initial.source.defaults!.capabilities!.speech_to_speech = { provider: "example", model: "duplex" };
  const { rerender } = render(<AgentHarness initial={initial} catalog={{}} />);
  expect(screen.queryByRole("region", { name: "Language model" })).not.toBeInTheDocument();
  const catalog = { speech_to_speech: { example: [{ id: "duplex", name: "Duplex", default: true, voices: null, requires_llm: true }] } };
  rerender(<AgentHarness initial={initial} catalog={catalog} />);
  expect(screen.getByRole("region", { name: "Language model" })).toBeVisible();
  expect(saved()).toEqual(initial.source);
});

test("Call settings Models presents six controls in order", () => {
  render(<DefaultsHarness />);
  const regions = screen.getAllByRole("region").map((region) => region.getAttribute("aria-label"));
  const modelType = screen.getByRole("combobox", { name: "AI agent type" });
  // AI agent type first, then TTS, LLM, STS, STT, Decisions in one panel.
  expect(modelType).toBeInTheDocument();
  expect(regions).toEqual(["Text-to-Speech (TTS)", "LLM", "Speech-to-Speech (STS)", "Speech to text", "Decisions"]);
  const firstRegion = document.querySelector('section[aria-label="Text-to-Speech (TTS)"]');
  expect((modelType.compareDocumentPosition(firstRegion!) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0).toBe(true);
  expect(saved()).toEqual(editorFixture.source);
});

test("Call settings type switch preserves every stored selection and fills only the new path", async () => {
  const initial = structuredClone(editorFixture);
  initial.source.defaults = {
    model_type: "llm",
    capabilities: {
      llm: { provider: "google", model: "saved-llm" },
      text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "kept" }, credential_name: "office" },
      speech_to_text: { provider: "morse_code", model: "morse" },
    },
  };
  render(<DefaultsHarness initial={initial} />);
  fireEvent.keyDown(screen.getByRole("combobox", { name: "AI agent type" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: "Speech-to-Speech" }));
  const next = saved();
  expect(next.defaults.model_type).toBe("speech_to_speech");
  expect(next.defaults.capabilities.llm).toEqual(initial.source.defaults?.capabilities?.llm);
  expect(next.defaults.capabilities.text_to_speech).toEqual(initial.source.defaults?.capabilities?.text_to_speech);
  expect(next.defaults.capabilities.speech_to_text).toEqual(initial.source.defaults?.capabilities?.speech_to_text);
  expect(next.defaults.capabilities.speech_to_speech).toMatchObject({ provider: expect.any(String) });
  fireEvent.keyDown(screen.getByRole("combobox", { name: "AI agent type" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: "LLM + Text-to-Speech" }));
  expect(saved().defaults.capabilities).toEqual(next.defaults.capabilities);
});

test("Agent Models shows inherited values editable and keeps an inactive override visible and marked", async () => {
  const initial = structuredClone(editorFixture);
  initial.source.defaults = {
    model_type: "llm",
    capabilities: {
      llm: { provider: "google", model: "gemini-2.5-flash" },
      text_to_speech: { provider: "deepgram", model: "flux" },
      speech_to_text: { provider: "morse_code", model: "morse" },
    },
  };
  const intake = initial.source.participants.intake;
  if (intake?.type !== "agent") throw new Error("expected agent");
  delete intake.model_type;
  intake.capabilities = { speech_to_speech: { provider: "google", model: "custom-sts", options: { voice: "distinct" }, credential_name: "distinct" } };
  render(<AgentHarness initial={initial} />);
  expect(screen.getByRole("combobox", { name: "Model type" })).toHaveTextContent("Inherit from call settings");
  // Effective LLM path shows inherited values and stays editable while inheriting.
  const llm = within(screen.getByRole("region", { name: "Language model" }));
  expect(llm.getByRole("combobox", { name: "Provider" })).toBeEnabled();
  // Inactive STS override remains visible, marked inactive, and editable.
  const sts = within(screen.getByRole("region", { name: "Speech to speech" }));
  expect(screen.getAllByText(/inactive/i).length).toBeGreaterThan(0);
  expect(screen.getAllByText(/inactive/i)[0]).toBeVisible();
  expect(sts.getByRole("combobox", { name: "Provider" })).toBeEnabled();
  expect(saved()).toEqual(initial.source);
  // Editing the inactive override preserves the distinct credential and voice.
  fireEvent.keyDown(sts.getByRole("combobox", { name: "Provider" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: /Google/ }));
  expect(saved().participants.intake.capabilities.speech_to_speech.provider).toBe("google");
});

test("Participant type switch writes only the type with incomplete defaults and no catalog fetch", async () => {
  const initial = structuredClone(editorFixture);
  initial.source.defaults = {
    model_type: "llm",
    capabilities: { llm: { provider: "google", model: "gemini-2.5-flash" } },
  };
  const intake = initial.source.participants.intake;
  if (intake?.type !== "agent") throw new Error("expected agent");
  delete intake.model_type;
  delete intake.capabilities;
  const snapshot = structuredClone(initial.source);
  render(<AgentHarness initial={initial} catalog={{}} />);
  expect(screen.getByRole("combobox", { name: "Model type" })).toHaveTextContent("Inherit from call settings");
  // No mode is disabled and nothing loads: the switch needs no recommended model.
  fireEvent.keyDown(screen.getByRole("combobox", { name: "Model type" }), { key: "ArrowDown" });
  expect(await screen.findByRole("option", { name: "Speech-to-Speech" })).not.toHaveAttribute("aria-disabled", "true");
  fireEvent.click(await screen.findByRole("option", { name: "Speech-to-Speech" }));
  const switched = saved();
  expect(switched.participants.intake.model_type).toBe("speech_to_speech");
  expect(switched.participants.intake).not.toHaveProperty("capabilities");
  expect(switched.defaults).toEqual(snapshot.defaults);
  expect(screen.queryByText(/loading models/i)).not.toBeInTheDocument();
  fireEvent.keyDown(screen.getByRole("combobox", { name: "Model type" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: "Inherit from call settings" }));
  expect(saved()).toEqual(snapshot);
});

test("only connected compatible providers appear after loading the agent selector", async () => {
  const client = createModelCatalogClient("tenant", async url => String(url).includes("providers?")
    ? Response.json({ providers: [{id: "mistral", credential_available: false}, {id:"connected",credential_available:true}] })
    : Response.json({models: hydraCatalog.speech_to_text!.mistral}));
  render(<ModelCatalogClientContext value={client}>
    <AgentHarness initial={hydraFixture(false)} catalog={hydraCatalog} />
  </ModelCatalogClientContext>);
  const field = within(screen.getByRole("region", {name: "Speech to text"}));
  expect(field.getByRole("status")).toBeVisible();
  fireEvent.click(field.getByRole("combobox", {name: "Provider"}));
  expect(await screen.findByRole("option", {name: /connected/i})).toBeVisible();
  expect(screen.queryByRole("option", {name: "Mistral"})).toBeNull();
});

test("Hydra accepts off and explicit inheritance, checks compatibility and refuses agent VAD", () => {
  const {source} = hydraFixture(false);
  const agent = source.participants.intake;
  if (agent.type !== "agent") throw Error("missing intake");
  agent.first_message = { mode: "wait_for_input" };
  const issues = () => transcriptSelectionIssues(source, hydraCatalog);
  expect(issues()).toEqual([]);
  agent.inherit_speech_to_text = true;
  expect(issues()).toEqual([]);
  source.defaults!.capabilities!.speech_to_text = {provider: "morse_code", model:"morse"};
  expect(issues()).toHaveLength(1);
  delete agent.inherit_speech_to_text;
  agent.capabilities = {speech_to_text: {...source.defaults!.capabilities!.speech_to_text, vad:true}};
  expect(issues()[0].path.at(-1)).toEqual("vad");
});

test("Hydra can use an independent recognizer even when using the caller's provider", async () => {
  const initial = hydraFixture(false);
  render(<AgentHarness initial={initial} catalog={hydraCatalog} />);
  const field = within(screen.getByRole("region", { name: "Speech to text" }));
  const provider = field.getByRole("combobox", { name: "Provider" });
  expect(provider).toHaveTextContent("Not configured");
  fireEvent.click(provider);
  const mistral = await screen.findByRole("option", { name: "Mistral" });
  expect(screen.queryByRole("option", { name: /Deepgram|Morse/ })).not.toBeInTheDocument();
  fireEvent.click(mistral);
  expect(saved().participants.intake.capabilities.speech_to_text).toEqual({ provider: "mistral", model: "voxtral-mini-transcribe-realtime-3-1" });
  expect(saved().defaults.capabilities.speech_to_text.vad).toBe(true);
});

test("a saved Hydra recognizer stays on Voxtral 3.0 until the agent explicitly selects 3.1", async () => {
  const initial = hydraFixture();
  const original = { provider: "mistral", model: "voxtral-mini-transcribe-realtime-3-0" };
  initial.source.participants.intake!.capabilities = { speech_to_text: original };
  render(<AgentHarness initial={initial} catalog={hydraCatalog} />);
  const field = within(screen.getByRole("region", { name: "Speech to text" }));
  const model = field.getByRole("combobox", { name: "Model" });
  expect(saved().participants.intake.capabilities.speech_to_text).toEqual(original);
  fireEvent.click(model);
  const next = await screen.findByRole("option", { name: /Voxtral.*3[.]1/ });
  expect(screen.getAllByRole("option")[0]).toBe(next);
  expect(next).toHaveTextContent("Recommended");
  expect(screen.getByRole("option", { name: /Voxtral.*3[.]0.*selected/ })).toBeVisible();
  fireEvent.click(next);
  expect(model).toHaveTextContent("3.1");
  expect(saved().participants.intake.capabilities.speech_to_text).toEqual({
    provider: "mistral", model: "voxtral-mini-transcribe-realtime-3-1",
  });
  expect(saved().defaults).toEqual(initial.source.defaults);
  fireEvent.click(model);
  fireEvent.click(await screen.findByRole("option", { name: /Voxtral.*3[.]0/ }));
  expect(saved().participants.intake.capabilities.speech_to_text).toEqual(original);
});

test("Hydra in call settings points to agent transcription", () => {
  render(<DefaultsHarness initial={hydraFixture()} catalog={hydraCatalog} />);
  expect(screen.getByText(/each agent.s Models tab/)).toBeVisible();
});

test("an agent can opt into call settings, choose the same model independently, then turn transcription off", async () => {
  render(<AgentHarness initial={hydraFixture(false)} catalog={hydraCatalog} />);
  const field = within(screen.getByRole("region", { name: "Speech to text" }));
  const choose = async (name: string) => {
    fireEvent.click(field.getByRole("combobox", { name: "Provider" }));
    fireEvent.click(await screen.findByRole("option", { name }));
  };
  await choose("Inherit from call settings");
  expect(saved().participants.intake.inherit_speech_to_text).toBe(true);
  expect(saved().participants.intake.capabilities?.speech_to_text).toBeUndefined();
  expect(field.getByText(/Voxtral Mini/)).toBeVisible();
  await choose("Mistral");
  expect(saved().participants.intake.inherit_speech_to_text).toBeUndefined();
  expect(saved().participants.intake.capabilities.speech_to_text).not.toHaveProperty("vad");
  await choose("Not configured");
  expect(saved().participants.intake.capabilities?.speech_to_text).toBeUndefined();
  expect(saved().participants.intake.inherit_speech_to_text).toBeUndefined();
  expect(saved().defaults.capabilities.speech_to_text.vad).toBe(true);
});

test("an unavailable saved recognizer is visible but cannot be selected again", async () => {
  render(<AgentHarness initial={hydraFixture()} catalog={{ ...hydraCatalog, speech_to_text: {} }} />);
  const field = within(screen.getByRole("region", { name: "Speech to text" }));
  const provider = field.getByRole("combobox", { name: "Provider" });
  expect(provider).toHaveTextContent(/mistral \(saved\)/i);
  expect(field.getByRole("alert")).toHaveTextContent(/saved model is unavailable/);
  fireEvent.click(provider);
  expect(await screen.findByRole("option", { name: /mistral \(saved\)/i })).toHaveAttribute("aria-disabled", "true");
});

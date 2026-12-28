import { useState } from "react";
import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, expect, test } from "vitest";
import { DefaultsPanel } from "./defaults-panel";
import { AgentModelsPanel } from "./agent-models-panel";
import { editorFixture } from "./editorFixtures";
import { fishSpeechCatalog, modelCatalogFixture } from "../modelCatalogFixtures";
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
      model_inference: { provider: "google", model: "gemini-2.5-flash" },
    },
  };
  return initial;
}

test("call settings explain the LLM requirement without adding a second selector", async () => {
  render(<DefaultsHarness initial={fishAgent()} catalog={fishSpeechCatalog} />);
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
  delete initial.source.defaults!.capabilities!.model_inference;
  render(<DefaultsHarness initial={initial} catalog={fishSpeechCatalog} />);
  const speech = within(screen.getByRole("region", { name: "Speech-to-Speech (STS)" }));
  expect(speech.getByText(/Choose an LLM above/)).toBeVisible();
});

test("inheriting Live 3 shows the editable call language model once without writing an override", () => {
  const initial = fishAgent();
  render(<AgentHarness initial={initial} catalog={fishSpeechCatalog} />);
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
    model_inference: { provider: "openai", model: "gpt-5", credential_name: "office", provider_options: { temperature: 0.3 } },
    text_to_speech: { provider: "deepgram", model: "flux" },
  };
  render(<AgentHarness initial={initial} catalog={fishSpeechCatalog} />);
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
  expect(saved().participants.intake.capabilities.model_inference).toEqual(initial.source.participants.intake!.capabilities!.model_inference);
  const restored = within(screen.getByRole("region", { name: "Language model" }));
  expect(restored.getByText(/Set for this agent/)).toBeVisible();
  fireEvent.keyDown(restored.getByRole("combobox", { name: "Provider" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: /Google/ }));
  expect(saved().participants.intake.capabilities).not.toHaveProperty("model_inference");
  expect(restored.getByText(/Inherited from call settings/)).toBeVisible();
});

test("a missing language model has instructions beside the required control", () => {
  const initial = fishAgent();
  delete initial.source.defaults!.capabilities!.model_inference;
  render(<AgentHarness initial={initial} catalog={fishSpeechCatalog} />);
  const llm = screen.getByRole("region", { name: "Language model" });
  expect(llm).toHaveAccessibleDescription(/Required for replies. Choose a provider and model/);
});

test.each([["fish_audio", "realtime-1-mini"], ["other", "live-3"], ["constructor", "live-3"]])(
  "%s / %s overrides Live 3 without exposing a call language model",
  (provider, model) => {
    const initial = fishAgent();
    initial.source.participants.intake!.capabilities = { speech_to_speech: { provider, model } };
    render(<AgentHarness initial={initial} catalog={fishSpeechCatalog} />);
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
  expect(regions).toEqual(["Text-to-Speech (TTS)", "LLM", "Speech-to-Speech (STS)", "Speech-to-Text (STT)", "Decisions"]);
  const firstRegion = document.querySelector('section[aria-label="Text-to-Speech (TTS)"]');
  expect((modelType.compareDocumentPosition(firstRegion!) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0).toBe(true);
  expect(saved()).toEqual(editorFixture.source);
});

test("Call settings type switch preserves every stored selection and fills only the new path", async () => {
  const initial = structuredClone(editorFixture);
  initial.source.defaults = {
    model_type: "llm",
    capabilities: {
      model_inference: { provider: "google", model: "saved-llm" },
      text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "kept" }, credential_name: "office" },
      speech_to_text: { provider: "morse", model: "morse" },
    },
  };
  render(<DefaultsHarness initial={initial} />);
  fireEvent.keyDown(screen.getByRole("combobox", { name: "AI agent type" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: "Speech-to-Speech" }));
  const next = saved();
  expect(next.defaults.model_type).toBe("speech_to_speech");
  expect(next.defaults.capabilities.model_inference).toEqual(initial.source.defaults?.capabilities?.model_inference);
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
      model_inference: { provider: "google", model: "gemini-2.5-flash" },
      text_to_speech: { provider: "deepgram", model: "flux" },
      speech_to_text: { provider: "morse", model: "morse" },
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
    capabilities: { model_inference: { provider: "google", model: "gemini-2.5-flash" } },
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

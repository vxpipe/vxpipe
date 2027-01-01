import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { ModelCatalogClientContext } from "./model-catalog-context";
import type { ModelCatalogClient } from "./model-catalog-client";
import { SourceView } from "./source-view";
import { ParticipantSource } from "./participant-source";
import { editorFixture } from "./editorFixtures";
import type { SourceDocument } from "./types";
import type { ModelCatalog } from "../modelCatalog";

afterEach(cleanup);

function elevenlabsDescriptor() {
  return { id: "eleven_flash_v2_5", name: "Eleven Flash v2.5", default: true, voices: { type: "free_text", parameter: "voice", default: "voice-id" } } as const;
}

function mockClient() {
  const catalog: ModelCatalog = {};
  return {
    providers: vi.fn(async () => [{ id: "elevenlabs" }, { id: "morse_code" }]),
    models: vi.fn(async (provider: string) => {
      if (provider === "elevenlabs") return [elevenlabsDescriptor()];
      if (provider === "morse_code") return [{ id: "morse", name: "Morse", default: true, voices: null }];
      return [];
    }),
    loadSelections: vi.fn(async () => {}),
    subscribe: () => () => {},
    close: () => {},
    getSnapshot: () => catalog,
  };
}

test("JSON preloads a new agent speech descriptor while allowing an incomplete draft", async () => {
  const client = mockClient();
  client.providers.mockResolvedValue([{ id: "fish_audio" }]);
  client.models.mockImplementation(async provider => provider === "fish_audio"
    ? [{ id: "live-3", name: "Live 3", default: false, voices: null, requires_llm: true }]
    : []);
  const onChange = vi.fn();
  const next = structuredClone(editorFixture.source);
  if (next.participants.intake?.type !== "agent") throw new Error("Missing intake agent");
  next.participants.intake.model_type = "speech_to_speech";
  next.participants.intake!.capabilities = { speech_to_speech: { provider: "fish_audio", model: "live-3" } };
  delete next.defaults!.capabilities!.llm;
  render(<ModelCatalogClientContext value={client as unknown as ModelCatalogClient}>
    <SourceView open onOpenChange={vi.fn()} source={editorFixture.source} catalog={{}} onChange={onChange} onFeedback={vi.fn()} />
  </ModelCatalogClientContext>);
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify(next) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  await waitFor(() => expect(onChange).toHaveBeenCalledOnce());
  expect(client.models).toHaveBeenCalledWith("fish_audio", "speech_to_speech");
});

function hiddenMorseClient() {
  const client = mockClient();
  client.providers.mockResolvedValue([]);
  client.models.mockRejectedValue(new Error("Model catalog access is unavailable"));
  return client;
}

test("flow JSON allows a rename with hidden local Morse speech", async () => {
  const client = hiddenMorseClient();
  const onChange = vi.fn();
  const next = { ...editorFixture.source, name: "Renamed" };
  render(<ModelCatalogClientContext value={client as unknown as ModelCatalogClient}>
    <SourceView open onOpenChange={vi.fn()} source={editorFixture.source} catalog={{}} onChange={onChange} onFeedback={vi.fn()} />
  </ModelCatalogClientContext>);
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify(next) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  await waitFor(() => expect(onChange).toHaveBeenCalledWith(expect.objectContaining({ source: next })));
  expect(client.models).not.toHaveBeenCalled();
});

test("agent JSON preserves a hidden hosted Morse voice when editing a prompt", async () => {
  const client = hiddenMorseClient();
  const document = structuredClone(editorFixture);
  const agent = document.source.participants.intake!;
  agent.capabilities = { text_to_speech: { provider: "morse_code_api", model: "morse_v1", options: { voice: "morse" } } };
  const onChange = vi.fn();
  render(<ModelCatalogClientContext value={client as unknown as ModelCatalogClient}>
    <ParticipantSource document={document} onChange={onChange} participantKey="intake" catalog={{}} heading="Agent" focusRequest={undefined}>{"child"}</ParticipantSource>
  </ModelCatalogClientContext>);
  fireEvent.click(screen.getByRole("button", { name: "Agent JSON" }));
  if (agent.type !== "agent") throw new Error("Missing intake agent");
  const next = { ...agent, prompt: agent.prompt + " Use the new booking system." };
  fireEvent.change(screen.getByRole("textbox", { name: "Agent JSON" }), { target: { value: JSON.stringify(next) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  await waitFor(() => expect(onChange).toHaveBeenCalledOnce());
  expect(onChange.mock.calls[0]![0].source.participants.intake).toEqual(next);
  expect(client.models).not.toHaveBeenCalled();
});

test("a new override cannot borrow a hidden default's provider to bypass voice validation", async () => {
  const client = hiddenMorseClient();
  const onChange = vi.fn();
  const next = structuredClone(editorFixture.source);
  next.participants.intake!.capabilities = { text_to_speech: next.defaults!.capabilities!.text_to_speech! };
  render(<ModelCatalogClientContext value={client as unknown as ModelCatalogClient}>
    <SourceView open onOpenChange={vi.fn()} source={editorFixture.source} catalog={{}} onChange={onChange} onFeedback={vi.fn()} />
  </ModelCatalogClientContext>);
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify(next) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  await waitFor(() => expect(screen.getByRole("alert")).toHaveTextContent("Model catalog access is unavailable"));
  expect(onChange).not.toHaveBeenCalled();
});

test("a disconnected commercial voice still needs validation on a rename", async () => {
  const client = mockClient();
  client.providers.mockResolvedValue([]);
  const source = structuredClone(editorFixture.source);
  source.defaults!.capabilities!.text_to_speech = { provider: "elevenlabs", model: "eleven_flash_v2_5" };
  const onChange = vi.fn();
  render(<ModelCatalogClientContext value={client as unknown as ModelCatalogClient}>
    <SourceView open onOpenChange={vi.fn()} source={source} catalog={{}} onChange={onChange} onFeedback={vi.fn()} />
  </ModelCatalogClientContext>);
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify({ ...source, name: "Renamed" }) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  await waitFor(() => expect(screen.getByRole("alert")).toHaveTextContent(/options\.voice|Choose a voice/i));
  expect(onChange).not.toHaveBeenCalled();
});

test("flow JSON dialog fetches a previously unloaded TTS model and blocks missing voice", async () => {
  const client = mockClient() as unknown as ModelCatalogClient;
  let current: SourceDocument = structuredClone(editorFixture);
  const onChange = vi.fn((next: SourceDocument) => { current = next; });
  render(<ModelCatalogClientContext value={client}>
    <SourceView open onOpenChange={vi.fn()} source={current.source} catalog={{}} onChange={onChange} onFeedback={vi.fn()} />
  </ModelCatalogClientContext>);
  const broken = structuredClone(editorFixture.source);
  broken.defaults!.capabilities!.text_to_speech = { provider: "elevenlabs", model: "eleven_flash_v2_5" } as never;
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify(broken) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  await waitFor(() => expect(screen.getByRole("alert")).toHaveTextContent(/options\.voice|tts_voice_required|Choose a voice/i));
  expect(onChange).not.toHaveBeenCalled();
});

test("participant JSON dialog validates an inactive TTS override with a different provider", async () => {
  const client = mockClient() as unknown as ModelCatalogClient;
  const document: SourceDocument = structuredClone(editorFixture);
  document.source.defaults = {
    model_type: "speech_to_speech",
    capabilities: { speech_to_speech: { provider: "morse_code", model: "morse" } },
  } as never;
  const onChange = vi.fn();
  render(<ModelCatalogClientContext value={client}>
    <ParticipantSource document={document} onChange={onChange} participantKey="intake" catalog={{}} heading="Agent" focusRequest={undefined}>{"child"}</ParticipantSource>
  </ModelCatalogClientContext>);
  fireEvent.click(screen.getByRole("button", { name: "Agent JSON" }));
  const current = JSON.parse((screen.getByRole("textbox", { name: "Agent JSON" }) as HTMLTextAreaElement).value);
  const next = { ...current, capabilities: { text_to_speech: { provider: "elevenlabs", model: "eleven_flash_v2_5" } } };
  fireEvent.change(screen.getByRole("textbox", { name: "Agent JSON" }), { target: { value: JSON.stringify(next) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  // Re-apply the same inactive selection without a voice: still blocked at options.voice.
  await waitFor(() => expect(screen.getByRole("alert")).toHaveTextContent(/options\.voice|Choose a voice/i));
  expect(onChange).not.toHaveBeenCalled();
});

test("flow JSON dialog accepts a valid catalog-backed voice and applies the draft", async () => {
  const client = mockClient() as unknown as ModelCatalogClient;
  let current: SourceDocument = structuredClone(editorFixture);
  const onChange = vi.fn((next: SourceDocument) => { current = next; });
  render(<ModelCatalogClientContext value={client}>
    <SourceView open onOpenChange={vi.fn()} source={current.source} catalog={{}} onChange={onChange} onFeedback={vi.fn()} />
  </ModelCatalogClientContext>);
  const valid = structuredClone(editorFixture.source);
  valid.defaults!.capabilities!.text_to_speech = { provider: "elevenlabs", model: "eleven_flash_v2_5", options: { voice: "voice-id" } } as never;
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify(valid) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  await waitFor(() => expect(onChange).toHaveBeenCalledOnce());
  expect(current.source.defaults!.capabilities!.text_to_speech).toMatchObject({ provider: "elevenlabs", model: "eleven_flash_v2_5" });
});

test("uses a supplied catalog even when the editor has no async model client", async () => {
  const source = structuredClone(editorFixture.source);
  const onChange = vi.fn();
  const catalog = { text_to_speech: { elevenlabs: [elevenlabsDescriptor()] } } as unknown as ModelCatalog;
  render(<SourceView open onOpenChange={vi.fn()} source={source} catalog={catalog} onChange={onChange} onFeedback={vi.fn()} />);
  const next = structuredClone(source);
  next.defaults!.capabilities!.text_to_speech = { provider: "elevenlabs", model: "eleven_flash_v2_5" };
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify(next) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  expect(await screen.findByRole("alert")).toHaveTextContent("defaults.capabilities.text_to_speech.options.voice");
  expect(onChange).not.toHaveBeenCalled();
});

test("a pending catalog lookup cannot overwrite a newer document", async () => {
  const client = mockClient();
  let resolve!: (models: ReturnType<typeof elevenlabsDescriptor>[]) => void;
  client.models.mockImplementationOnce(() => new Promise(done => { resolve = done; }));
  const onChange = vi.fn();
  const source = structuredClone(editorFixture.source);
  const view = (current: typeof source) => <ModelCatalogClientContext value={client as unknown as ModelCatalogClient}>
    <SourceView open onOpenChange={vi.fn()} source={current} catalog={{}} onChange={onChange} onFeedback={vi.fn()} />
  </ModelCatalogClientContext>;
  const { rerender } = render(view(source));
  const next = structuredClone(source);
  next.defaults!.capabilities!.text_to_speech = { provider: "elevenlabs", model: "eleven_flash_v2_5", options: { voice: "voice-id" } };
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify(next) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  rerender(view({ ...source, name: "Newer revision" }));
  resolve([elevenlabsDescriptor()]);
  await waitFor(() => expect(screen.queryByRole("button", {name: "Applying…"})).not.toBeInTheDocument());
  expect(onChange).not.toHaveBeenCalled();
});

test.each([
  { speechLoaded: true, eligible: true },
  { speechLoaded: false, eligible: true },
  { speechLoaded: true, eligible: false },
  { speechLoaded: false, eligible: false },
  { speechLoaded: true, eligible: false, unavailable: true },
  { speechLoaded: false, eligible: false, unavailable: true },
])("JSON checks the agent speech-to-text model when the speech catalog is loaded=$speechLoaded, eligible=$eligible, unavailable=$unavailable", async ({ speechLoaded, eligible, unavailable }) => {
  const client = mockClient();
  const speech = { id: "audio", name: "Audio", default: true, voices: null, requires_output_stt: true };
  const agentStt = { id: "clip", name: "Clip", default: true, voices: null, supports_agent_transcription: eligible };
  client.providers.mockResolvedValue(unavailable ? [{ id: "session" }] : [{ id: "session" }, { id: "recognition" }]);
  client.models.mockImplementation(async provider => provider === "session" ? [speech] : provider === "recognition" ? [agentStt] : []);
  const catalog: ModelCatalog = speechLoaded ? { speech_to_speech: { session: [speech] } } : {};
  const next = structuredClone(editorFixture.source);
  if (next.participants.intake?.type !== "agent") throw new Error("Missing intake agent");
  next.participants.intake = {
    ...next.participants.intake, model_type: "speech_to_speech",
    capabilities: {
      speech_to_speech: { provider: "session", model: "audio" },
      speech_to_text: { provider: "recognition", model: "clip" },
    },
  };
  const onChange = vi.fn();
  render(<ModelCatalogClientContext value={client as unknown as ModelCatalogClient}>
    <SourceView open onOpenChange={vi.fn()} source={editorFixture.source} catalog={catalog} onChange={onChange} onFeedback={vi.fn()} />
  </ModelCatalogClientContext>);
  fireEvent.change(screen.getByRole("textbox", { name: "Flow JSON" }), { target: { value: JSON.stringify(next) } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  if (eligible) await waitFor(() => expect(onChange).toHaveBeenCalledOnce());
  else {
    await waitFor(() => expect(client.providers).toHaveBeenCalledWith("speech_to_text"));
    expect(onChange).not.toHaveBeenCalled();
    expect(await screen.findByText(/for agent audio/)).toBeInTheDocument();
    expect(onChange).not.toHaveBeenCalled();
  }
  if (unavailable) expect(client.models).not.toHaveBeenCalledWith("recognition", "speech_to_text");
  else expect(client.models).toHaveBeenCalledWith("recognition", "speech_to_text");
});

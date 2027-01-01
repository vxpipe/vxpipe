import { hydraCatalog, hydraFixture, savedVoxtral30 } from "./hydraFixture";
import { libraryPhones } from "./library-phones-fixture";
import { withStoryVoiceCatalog } from "./withStoryVoiceCatalog";
import { useState } from "react";
import type { Meta, StoryObj } from "@storybook/react-vite";
import { expect, within } from "storybook/test";
import { EditorTheme } from "./EditorTheme";
import { InspectorShell } from "./inspector-primitives";
import { EntryHandlerField } from "./entry-handler-field";
import { MediaPolicyFields } from "./media-policy-fields";
import { WaitSoundsPanel } from "./wait-sounds-panel";
import { AdvancedPanel } from "./advanced-panel";
import { DefaultsPanel } from "./defaults-panel";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { newFlow, recommendedSelection } from "./seed";
import { connectedSpeech, diagnosticSpeech } from "./speechProviderFixtures";
import type { ModelCatalog } from "../modelCatalog";
import { editorStoryFixture as editorFixture, fishSpeechFixture, googleFlashLite } from "./editorFixtures";
import { validateSource } from "./validation";
import type { SourceDocument } from "./types";
import "../admin.css";

type Props = { backup?: string; panel: "direction" | "media" | "wait" | "advanced" | "defaults"; theme: "light" | "dark"; initial?: SourceDocument; catalog?: ModelCatalog };
const titles = { direction: "Handled by", media: "Media", wait: "Wait sounds", advanced: "Advanced", defaults: "Default capabilities" };
function SettingsPanelStory({ backup, panel, theme, initial = editorFixture, catalog = modelCatalogFixture }: Props) {
  const [document, onChange] = useState(() => backup === undefined ? initial : { ...libraryPhones(backup), readOnly: initial.readOnly });
  const props = { document, onChange, issues: validateSource(document.source) };
  return <EditorTheme theme={theme}><main className="min-h-screen bg-muted p-0 sm:p-6"><div className="mx-auto h-dvh min-h-[32rem] w-full sm:h-[calc(100dvh-3rem)] max-w-[34rem] overflow-hidden border border-border bg-background sm:rounded-md">
    <InspectorShell title="Call settings" subtitle={titles[panel]}>
      {panel === "direction" ? <EntryHandlerField {...props} />
        : panel === "defaults" ? <DefaultsPanel {...props} catalog={catalog} />
        : panel === "media" ? <MediaPolicyFields {...props} participantKey={null} />
        : panel === "wait" ? <WaitSoundsPanel {...props} /> : <AdvancedPanel {...props} />}
    </InspectorShell>
  </div></main></EditorTheme>;
}
const meta = {
  decorators: [withStoryVoiceCatalog],
  title: "Vxpipe/Console/Flow Editor/components/Call settings panels",
  component: SettingsPanelStory,
  parameters: { layout: "fullscreen" },
  args: { theme: "dark", panel: "direction" },
  argTypes: { theme: { control: "select", options: ["dark", "light"] } },
} satisfies Meta<typeof SettingsPanelStory>;
export default meta;
type Story = StoryObj<typeof meta>;
export const EntryHandler: Story = {
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByRole("combobox", { name: "Handled by" })).toBeVisible();
    await expect(canvas.queryByRole("button", { name: /Switch to/ })).not.toBeInTheDocument();
    canvasElement.dataset.editorStoryReady = "true";
  },
};
export const MediaAndRecording: Story = { args: { panel: "media", initial: { ...editorFixture, source: { ...editorFixture.source, media_policy: { audio_routes: { intake: ["caller"], caller: ["intake"] }, record_audio: false } } } } };
export const MediaRecordingOn: Story = { args: { panel: "media", initial: { ...editorFixture, source: { ...editorFixture.source, media_policy: { audio_routes: { intake: ["caller"], caller: ["intake"] }, record_audio: true } } } } };
export const WaitSounds: Story = { args: { panel: "wait", initial: { ...libraryPhones("second"), source: { ...libraryPhones("second").source, wait_sounds: { transfer_to_agent: "https://example.test/wait.wav", transfer_joining: null } } } } };
export const AllSilent: Story = { args: { panel: "wait", initial: { ...libraryPhones("second"), source: { ...libraryPhones("second").source, wait_sounds: null } } } };
export const Advanced: Story = { args: { panel: "advanced", initial: { ...editorFixture, source: { ...editorFixture.source, transfer_policy: { attempt_timeout_ms: 900 } } } } };
export const HistoricalReadOnly: Story = { args: { panel: "advanced", initial: { ...editorFixture, readOnly: true } } };
export const DefaultModels: Story = { args: { panel: "defaults", initial: { ...editorFixture, source: { ...editorFixture.source, defaults: { model_type: "llm", capabilities: {
  llm: { provider: "google", model: "gemini-2.5-flash" },
  text_to_speech: { provider: "morse_code", model: "morse" },
  speech_to_text: { provider: "morse_code", model: "morse" },
} } } } } };
export const FishLive3Defaults: Story = {
  args: { panel: "defaults", theme: "light", initial: fishSpeechFixture("live-3") },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(await canvas.findByRole("region", { name: "LLM" })).toBeVisible();
    await expect(canvas.getByText(/uses the LLM above/)).toBeVisible();
  },
};
export const BothFamiliesPreserved: Story = { args: { panel: "defaults", initial: { ...editorFixture, source: { ...editorFixture.source, defaults: { model_type: "speech_to_speech", capabilities: {
  llm: { provider: "google", model: "gemini-2.5-flash" },
  text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "haley" } },
  speech_to_speech: { provider: "google", model: "gemini-3.8-live" },
  speech_to_text: { provider: "morse_code", model: "morse" },
} } } } } };
export const SavedVoice: Story = { args: { panel: "defaults", initial: { ...editorFixture, source: { ...editorFixture.source, defaults: { model_type: "llm", capabilities: {
  llm: { provider: "google", model: "gemini-2.5-flash" },
  text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "haley" } },
  speech_to_text: { provider: "morse_code", model: "morse" },
} } } } } };
export const LegacyModel: Story = { args: { panel: "defaults", initial: { ...editorFixture, source: { ...editorFixture.source, defaults: { model_type: "llm", capabilities: {
  llm: { provider: "google", model: "gemini-2.5-flash" },
  text_to_speech: { provider: "deepgram", model: "flux-haley-en", options: { encoding: "linear16", sample_rate: 48000 } },
  speech_to_text: { provider: "morse_code", model: "morse" },
} } } } } };
// Synthetic descriptor exercises the declared list contract; it is not a runtime provider.
export const KnownVoicesFixture: Story = { args: {
  panel: "defaults",
  catalog: { text_to_speech: { fixture: [{ id: "listed-voices", name: "Story fixture", default: true, voices: { type: "list", parameter: "speaker", values: [{ id: "a", name: "Alpha", default: true }, { id: "b", name: "Beta", default: false }] } }] } },
  initial: { ...editorFixture, source: { ...editorFixture.source, defaults: { model_type: "llm", capabilities: {
    llm: { provider: "fixture", model: "test" },
    text_to_speech: { provider: "fixture", model: "listed-voices", options: { speaker: "a" } },
    speech_to_text: { provider: "morse_code", model: "morse" },
  } } } },
} };
export const StructuredOptionsFixture: Story = { args: { panel: "defaults", initial: { ...editorFixture, source: { ...editorFixture.source, defaults: { model_type: "llm", capabilities: {
  llm: { provider: "google", model: "gemini-2.5-flash" },
  speech_to_text: { provider: "morse_code", model: "morse" },
  text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "hannah", encoding: "linear16", sample_rate: 48000 }, provider_options: { example: { enabled: true, values: [null, "sample"] } } },
} } } } } };


const googleSpeech = structuredClone(editorFixture);
googleSpeech.source.defaults!.capabilities!.text_to_speech = {
  ...recommendedSelection(modelCatalogFixture, "text_to_speech", "google"),
  options: { voice: "Kore" },
};
export const GoogleFlash: Story = {
  name: "Default models · Gemini 3.8 Flash TTS",
  args: { panel: "defaults", theme: "light", initial: googleSpeech },
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Text-to-Speech (TTS)" }));
    await expect(field.getByRole("combobox", { name: "Model" })).toHaveTextContent("Gemini 3.8 Flash TTS");
    await expect(await field.findByRole("button", { name: "Voice: Kore" })).toBeVisible();
  },
};

const liteSpeech = structuredClone(editorFixture);
liteSpeech.source.defaults!.capabilities!.text_to_speech = googleFlashLite;
export const GoogleFlashLite: Story = {
  name: "Default models · Gemini 3.8 Flash-Lite TTS",
  args: { panel: "defaults", theme: "light", initial: liteSpeech },
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Text-to-Speech (TTS)" }));
    await expect(field.getByRole("combobox", { name: "Model" })).toHaveTextContent("Gemini 3.8 Flash-Lite TTS");
    await expect(await field.findByRole("button", { name: "Voice: Kore" })).toBeVisible();
  },
};

export const ZenMux: Story = {
  args: {
    panel: "defaults",
    initial: { ...editorFixture, source: { ...editorFixture.source, conversation_languages: ["es-MX", "en-US"],
      defaults: { model_type: "llm", capabilities: {
        llm: { provider: "google", model: "gemini-2.5-flash" },
        speech_to_text: { provider: "morse_code", model: "morse" },
        text_to_speech: { provider: "zenmux", model: "google/gemini-3.1-flash-tts-preview",
          credential_name: "office", options: { voice: "Kore" } } } } } },
  },
};

const missingHandler = structuredClone(editorFixture);
missingHandler.source.incoming_call!.handled_by = "";
export const MissingHandler: Story = {
  args: { initial: missingHandler, theme: "light" },
  play: async ({ canvasElement }) => {
    await expect(within(canvasElement).getByRole("combobox", { name: "Handled by" })).toHaveTextContent("Choose a handler");
  },
};

const transferHandler = structuredClone(editorFixture);
transferHandler.source.incoming_call!.handled_by = "specialist";
export const TransferOnlyHandler: Story = {
  args: { initial: transferHandler, theme: "light" },
  play: async ({ canvasElement }) => {
    await expect(within(canvasElement).getByText(/Choose another handler/)).toBeVisible();
  },
};

const recovery = structuredClone(editorFixture);
recovery.source.participants.caller = { type: "human", connection: { service: "asterisk_demo", connection_type: "sip", mode: "receive", admission: "start_call", number: "1001" } };
recovery.source.participants.specialist = { type: "human", connection: { service: "asterisk_demo", connection_type: "sip", mode: "dial", number: "1002" } };
recovery.source.transfer_policy = { recovery_destination: "specialist" };
export const SpeechRecovery: Story = {
  args: { initial: recovery, panel: "advanced", theme: "light" },
  play: async ({ canvasElement }) => {
    await expect(within(canvasElement).getByText(/SIP connection cannot transfer/)).toBeVisible();
  },
};

export const PhoneHandler: Story = {
  args: { backup: "second", theme: "light" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByRole("combobox", { name: "Handled by" })).toHaveTextContent(/^Librarian$/);
    await expect(canvas.getByRole("combobox", { name: "If unanswered" })).toHaveTextContent("Backup librarian");
    await expect(canvas.queryByRole("spinbutton")).toBeNull();
  },
};
export const MissingBackup: Story = {
  args: { backup: "former_desk", theme: "light" },
  play: async ({ canvasElement }) => {
    await expect(within(canvasElement).getByText(/Choose another backup/)).toBeVisible();
  },
};
export const AgentBackupReadOnly: Story = {
  args: { backup: "reception", initial: { ...editorFixture, readOnly: true }, theme: "light" },
  play: async ({ canvasElement }) => {
    await expect(within(canvasElement).getByRole("combobox", { name: "If unanswered" })).toBeDisabled();
  },
};

export const Hydra: Story = {
  args: { theme: "light", panel: "defaults", catalog: hydraCatalog, initial: hydraFixture(true, savedVoxtral30) },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByText(/each agent’s Models tab/)).toBeVisible();
  },
};

export const Voxtral31: Story = {
  name: "Default models · Voxtral 3.1",
  args: { theme: "light", panel: "defaults", catalog: hydraCatalog, initial: hydraFixture(false) },
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Speech to text" }));
    await expect(field.getByRole("combobox", { name: "Model" })).toHaveTextContent("Voxtral Mini 3.1");
  },
};

const noSpeech: ModelCatalog = { llm: connectedSpeech.llm, speech_to_text: {}, text_to_speech: {}, speech_to_speech: {} };
function newCallSettings(catalog: ModelCatalog) {
  return { panel: "defaults", theme: "light", catalog, initial: newFlow(catalog, { direction: "incoming" }) } as const;
}
export const DiagnosticsOff: Story = {
  args: newCallSettings(connectedSpeech),
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const tts = within(await canvas.findByRole("region", { name: "Text-to-Speech (TTS)" }));
    const stt = within(canvas.getByRole("region", { name: "Speech to text" }));
    await expect(tts.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Rime");
    await expect(stt.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Soniox");
  },
};
export const DiagnosticsOn: Story = {
  args: newCallSettings(diagnosticSpeech),
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    for (const name of ["Speech to text", "Text-to-Speech (TTS)"]) {
      const field = within(await canvas.findByRole("region", { name }));
      await expect(field.getByRole("combobox", { name: "Provider" })).toHaveTextContent("MorseCode Local");
    }
  },
};
export const NoSpeechProviders: Story = {
  args: newCallSettings(noSpeech),
  play: async ({ canvasElement }) => {
    await expect(await within(canvasElement).findAllByText(/Connect one in Integrations/)).toHaveLength(3);
  },
};

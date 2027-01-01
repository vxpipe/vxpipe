import { connectedSpeech } from "./speechProviderFixtures";
import { hydraCatalog, hydraFixture, savedVoxtral30 } from "./hydraFixture";
import { withStoryVoiceCatalog } from "./withStoryVoiceCatalog";
import { toolCatalogFixture } from "./toolCatalogFixture";
import { useInspectorFixture } from "./useInspectorFixture";
import { Inspector } from "./inspector";
import type { Meta, StoryObj } from "@storybook/react-vite";
import { expect, userEvent, within } from "storybook/test";
import { EditorTheme } from "./EditorTheme";
import type { AgentInspectorTab } from "./agent-inspector";
import { editorStoryFixture as editorFixture, fishSpeechFixture } from "./editorFixtures";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import type { ModelCatalog } from "../modelCatalog";
import type { ToolCatalog } from "./inspectorTypes";
import type { SourceDocument } from "./types";
import { recommendedSelection } from "./seed";
import "../admin.css";

type Props = { theme: "light" | "dark"; initial: SourceDocument; initialTab: AgentInspectorTab; toolCatalog?: ToolCatalog; catalog?: ModelCatalog };
function AgentInspectorStory({ theme, initial, initialTab, toolCatalog = toolCatalogFixture, catalog = modelCatalogFixture }: Props) {
  const props = useInspectorFixture(initial, "intake", initialTab);
  return <EditorTheme theme={theme}><main className="min-h-screen bg-muted p-0 sm:p-6"><div className="mx-auto h-dvh min-h-[32rem] w-full max-w-[34rem] overflow-hidden border border-border bg-background sm:h-[calc(100dvh-3rem)] sm:rounded-md">
    <Inspector {...props} catalog={catalog} lookups={{ asteriskAccounts: [], telephonyServices: [], credentialNames: { deepgram: ["production"] }, mcpIntegrations: ["calendar", "support"], toolCatalog }} />
  </div></main></EditorTheme>;
}
const initial = structuredClone(editorFixture);
initial.source.defaults = { model_type: "llm", capabilities: {
  llm: { provider: "google", model: "gemini-2.5-flash" },
  text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "hannah" } },
  speech_to_text: { provider: "morse_code", model: "morse" },
} };
initial.source.participants.reviewer = { type: "agent", prompt: "Help with billing questions.", description: "Billing specialist" };
const voice = structuredClone(initial);
voice.source.participants.intake!.capabilities = { text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "haley" } } };
const speechToSpeech = structuredClone(initial);
speechToSpeech.source.defaults = { model_type: "speech_to_speech", capabilities: {
  speech_to_speech: recommendedSelection(modelCatalogFixture, "speech_to_speech", "google"),
  speech_to_text: { provider: "morse_code", model: "morse" },
} };
const fixed = structuredClone(initial);
if (fixed.source.participants.intake?.type === "agent") fixed.source.participants.intake.first_message = { mode: "fixed_text", text: "Hello, how can I help you today?" };
const tools = structuredClone(initial);
if (tools.source.participants.intake?.type === "agent") tools.source.participants.intake.tools = {
  get_current_time: { type: "platform", tool: "get_current_time" },
  calendar__find_slots: { type: "mcp", integration: "calendar", tool: "find_slots", conversation_mode: "non_blocking" },
  hangup: { type: "platform", tool: "hangup" },
};
const invalidLegacyTransfer = structuredClone(initial);
if (invalidLegacyTransfer.source.participants.intake?.type === "agent") invalidLegacyTransfer.source.participants.intake.transfer_history = { mode: "last_n_spoken", turns: 0 };
const emptyVariables = structuredClone(initial);
delete emptyVariables.source.call_variables;
const intake = emptyVariables.source.participants.intake;
if (intake?.type === "agent") delete intake.variable_permissions;
const meta = {
  decorators: [withStoryVoiceCatalog],
  title: "Vxpipe/Console/Flow Editor/components/Agent inspector",
  component: AgentInspectorStory,
  parameters: { layout: "fullscreen" },
  args: { theme: "dark", initial, initialTab: "prompt" },
  argTypes: { theme: { control: "select", options: ["dark", "light"] } },
} satisfies Meta<typeof AgentInspectorStory>;
export default meta;
type Story = StoryObj<typeof meta>;
// Adapted from the committed Callpipe component and page stories.
export const AgentInspectorDefault: Story = { play: async ({ canvasElement }) => {
  const canvas = within(canvasElement);
  await expect(canvas.findByLabelText("Agent name")).resolves.toHaveValue("intake");
  await expect(canvas.findByRole("tab", { name: "Data" })).resolves.toBeInTheDocument();
} };
export const AgentVariables: Story = { args: { initialTab: "variables" }, play: async ({ canvasElement }) => {
  const canvas = within(canvasElement);
  await expect(canvas.findByRole("combobox", { name: "appointment access for intake" })).resolves.toHaveTextContent("Read and write");
  await expect(canvas.queryByRole("button", { name: "Add section" })).not.toBeInTheDocument();
} };
export const EmptyAgentVariables: Story = { args: { initialTab: "variables", initial: emptyVariables } };
export const ReadOnlyAgentVariables: Story = { args: { initialTab: "variables", initial: { ...initial, readOnly: true } } };
export const AgentTransfers: Story = { args: { initialTab: "transfers" }, play: async ({ canvasElement }) => {
  const canvas = within(canvasElement);
  const destinations = within(await canvas.findByRole("region", { name: "Allowed destinations" }));
  await expect(destinations.getByText("specialist")).toBeInTheDocument();
  await expect(destinations.queryByText("Human destination")).not.toBeInTheDocument();
  await expect(canvas.findByRole("button", { name: "Add destination" })).resolves.toBeInTheDocument();
} };
export const InvalidLegacyTransfer: Story = { args: { initialTab: "transfers", initial: invalidLegacyTransfer } };
export const VoiceAndModel: Story = { name: "Models", args: { initialTab: "voice", initial: voice } };
const savedGoogle = structuredClone(initial);
savedGoogle.source.participants.intake!.capabilities = {
  text_to_speech: { provider: "google", model: "gemini-3.1-flash-tts-preview", options: { voice: "Puck" } },
};
export const SavedGooglePreview: Story = {
  name: "Models · Saved Gemini 3.1 Flash TTS Preview",
  args: { theme: "light", initialTab: "voice", initial: savedGoogle },
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Text to speech" }));
    await expect(field.getByRole("combobox", { name: "Model" })).toHaveTextContent("Gemini 3.1 Flash TTS Preview");
    await expect(await field.findByRole("button", { name: "Voice: Puck" })).toBeVisible();
  },
};
export const SpeechToSpeech: Story = { args: { initialTab: "voice", initial: speechToSpeech } };
const fishModels = { initialTab: "voice", theme: "light" } as const;
export const FishLive3: Story = {
  args: { ...fishModels, initial: fishSpeechFixture("live-3") },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const llm = within(await canvas.findByRole("region", { name: "Language model" }));
    await expect(llm.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Google");
    await expect(canvas.queryByRole("region", { name: "Text to speech" })).not.toBeInTheDocument();
  },
};
export const FishLive3Override: Story = {
  args: { ...fishModels, initial: fishSpeechFixture("live-3", "override") },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const llm = within(await canvas.findByRole("region", { name: "Language model" }));
    await expect(llm.getByRole("combobox", { name: "Provider" })).toHaveTextContent("OpenAI");
    await expect(canvas.queryByText("Inactive")).not.toBeInTheDocument();
  },
};
export const FishLive3MissingLlm: Story = {
  args: { ...fishModels, initial: fishSpeechFixture("live-3", "missing") },
  play: async ({ canvasElement }) => {
    const llm = within(await within(canvasElement).findByRole("region", { name: "Language model" }));
    await expect(llm.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Choose provider");
    await expect(llm.getByRole("combobox", { name: "Model" })).toBeDisabled();
  },
};
export const FishLive3ReadOnly: Story = {
  args: { ...fishModels, initial: { ...fishSpeechFixture("live-3"), readOnly: true } },
  play: async ({ canvasElement }) => {
    const llm = within(await within(canvasElement).findByRole("region", { name: "Language model" }));
    await expect(llm.getByRole("combobox", { name: "Provider" })).toBeDisabled();
    await expect(llm.getByRole("combobox", { name: "Model" })).toBeDisabled();
  },
};
export const FishRealtimeMini: Story = {
  name: "Fish Realtime1-Mini",
  args: { ...fishModels, initial: fishSpeechFixture("realtime-1-mini") },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const page = within(canvasElement.ownerDocument.body);
    const speech = within(await canvas.findByRole("region", { name: "Speech to speech" }));
    const model = speech.getByRole("combobox", { name: "Model" });
    await userEvent.click(model);
    await userEvent.click(await page.findByRole("option", { name: /Live 3.*Requires LLM/ }));
    await expect(await canvas.findByRole("region", { name: "Language model" })).toBeVisible();
    await userEvent.click(model);
    await userEvent.click(await page.findByRole("option", { name: "Realtime1-Mini" }));
    await expect(canvas.queryByRole("region", { name: "Language model" })).not.toBeInTheDocument();
  },
};
const inactiveOverride = structuredClone(initial);
if (inactiveOverride.source.participants.intake?.type === "agent") {
  inactiveOverride.source.participants.intake.model_type = "llm";
  inactiveOverride.source.participants.intake.capabilities = {
    text_to_speech: { provider: "deepgram", model: "flux", options: { voice: "haley" }, credential_name: "distinct" },
    speech_to_speech: { provider: "google", model: "gemini-3.8-live" },
  };
}
export const InactiveOverrideVisible: Story = { args: { initialTab: "voice", initial: inactiveOverride } };
export const FixedFirstMessage: Story = { args: { initial: fixed } };
export const Tools: Story = { args: { initialTab: "tools", initial: tools } };
const savedConnection = "00000001-0000-4000-8000-000000000001";
export const SavedMcpTools: Story = { args: { initialTab: "tools", toolCatalog: {
  mcpAvailable: true,
  integrationLabels: { [savedConnection]: "mimepad" },
  tools: [{ type: "mcp", integration: savedConnection, tool: "list_notes", description: "List notes.", registered_name: "mimepad__list_notes" }],
} } };
export const Presence: Story = { name: "Media", args: { initialTab: "presence" } };
export const ReadOnly: Story = { args: { initial: { ...fixed, readOnly: true } } };
export const AddToolSource: Story = { args: { initialTab: "tools", initial: tools }, play: async ({ canvasElement }) => {
  await userEvent.click(await within(canvasElement).findByRole("button", { name: "Add tool" }));
  await expect(within(canvasElement.ownerDocument.body).findByRole("dialog")).resolves.toBeInTheDocument();
} };
export const AddToolOptions: Story = { args: { initialTab: "tools", initial: tools }, play: async ({ canvasElement }) => {
  await userEvent.click(await within(canvasElement).findByRole("button", { name: "Edit calendar · find_slots" }));
  await expect(within(canvasElement.ownerDocument.body).findByRole("combobox", { name: "Conversation mode" })).resolves.toHaveTextContent("Non-blocking");
} };

export const McpToolSelection: Story = { args: { initialTab: "tools", initial: tools }, play: async ({ canvasElement }) => {
  await userEvent.click(await within(canvasElement).findByRole("button", { name: "Add tool" }));
  const page = within(canvasElement.ownerDocument.body);
  await userEvent.click(await page.findByRole("button", { name: "calendar" }));
  await userEvent.click(await page.findByRole("checkbox", { name: "book_slot" }));
  await expect(page.findByRole("button", { name: "Add 1 tool" })).resolves.toBeEnabled();
} };

export const McpAllTools: Story = { args: { initialTab: "tools", initial: tools }, play: async ({ canvasElement }) => {
  await userEvent.click(await within(canvasElement).findByRole("button", { name: "Add tool" }));
  const page = within(canvasElement.ownerDocument.body);
  await userEvent.click(await page.findByRole("button", { name: "calendar" }));
  await userEvent.click(await page.findByRole("checkbox", { name: "Include all tools" }));
  await userEvent.click(await page.findByRole("checkbox", { name: "Non-blocking book_slot" }));
  await expect(page.queryByRole("combobox", { name: "Conversation mode" })).not.toBeInTheDocument();
  await expect(page.findByRole("button", { name: "Add 17 tools" })).resolves.toBeEnabled();
} };

const hydra = { initialTab: "voice", theme: "light", catalog: hydraCatalog, initial: hydraFixture() } as const;
export const Hydra: Story = {
  args: { ...hydra, initial: hydraFixture(true, savedVoxtral30) },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const field = within(await canvas.findByRole("region", { name: "Speech to text" }));
    await expect(field.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Mistral");
    await expect(field.getByRole("combobox", { name: "Model" })).toHaveTextContent("Voxtral Mini 3.0");
    await expect(canvas.findByText("Hydra v1.1")).resolves.toBeVisible();
    const border = getComputedStyle(canvas.getByLabelText("Agent name")).borderTopColor;
    for (const control of [...canvas.getAllByRole("combobox"), await canvas.findByRole("button", { name: "Voice: Zoe" })]) {
      await expect(getComputedStyle(control).borderTopColor).toBe(border);
    }
  },
};
export const HydraVoxtral31: Story = {
  name: "Hydra · Voxtral 3.1",
  args: hydra,
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Speech to text" }));
    await expect(field.getByRole("combobox", { name: "Model" })).toHaveTextContent("Voxtral Mini 3.1");
    await expect(field.queryByRole("switch")).toBeNull();
  },
};
export const HydraMissingRecognizer: Story = { name: "Hydra · Not configured",
  args: { ...hydra, initial: hydraFixture(false) },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const field = within(await canvas.findByRole("region", { name: "Speech to text" }));
    await expect(field.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Not configured");
  },
};
const inheritedHydra = hydraFixture(false);
const inheritedAgent = inheritedHydra.source.participants.intake;
if (inheritedAgent?.type === "agent") inheritedAgent.inherit_speech_to_text = true;
export const HydraInherit: Story = {
  args: { ...hydra, initial: inheritedHydra },
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Speech to text" }));
    await expect(field.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Inherit from call settings");
    await expect(field.getByText(/Voxtral Mini/)).toBeVisible();
  },
};
const incompatibleHydra = structuredClone(inheritedHydra);
incompatibleHydra.source.defaults!.capabilities!.speech_to_text = { provider: "morse_code", model: "morse" };
export const HydraIncompatibleDefault: Story = {
  args: { ...hydra, initial: incompatibleHydra },
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Speech to text" }));
    await expect(field.getByRole("alert")).toHaveTextContent("Choose a compatible speech-to-text model");
  },
};
export const HydraNoCompatibleConnection: Story = {
  args: { ...hydra, initial: hydraFixture(false), catalog: { ...hydraCatalog, speech_to_text: {} } },
};
export const HydraUnavailableRecognizer: Story = {
  args: { ...hydra, catalog: { ...hydraCatalog, speech_to_text: {} } },
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Speech to text" }));
    await expect(field.getByRole("combobox", { name: "Provider" })).toHaveTextContent("Mistral (saved)");
    await expect(field.getByRole("alert")).toHaveTextContent("The saved model is unavailable");
  },
};
export const HydraReadOnly: Story = {
  args: { ...hydra, initial: { ...hydra.initial, readOnly: true } },
  play: async ({ canvasElement }) => {
    const field = within(await within(canvasElement).findByRole("region", { name: "Speech to text" }));
    await expect(field.getByRole("combobox", { name: "Provider" })).toBeDisabled();
  },
};

const savedDiagnostic = structuredClone(speechToSpeech);
savedDiagnostic.source.defaults = { model_type: "speech_to_speech", capabilities: {
  speech_to_speech: { provider: "morse_code", model: "morse" },
} };
export const SavedDiagnosticAgent: Story = {
  args: { theme: "light", initialTab: "voice", initial: savedDiagnostic, catalog: connectedSpeech },
  play: async ({ canvasElement }) => {
    const fields = await within(canvasElement).findAllByRole("combobox", { name: "Provider" });
    await expect(fields.filter(field => field.textContent === "MorseCode Local (saved)")).toHaveLength(1);
  },
};

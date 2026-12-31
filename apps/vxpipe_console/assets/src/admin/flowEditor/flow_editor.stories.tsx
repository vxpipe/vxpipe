import { useEditorStoryExit } from "./useEditorStoryExit";
import { demoTenant } from "../flowFixtures";
import { toolCatalogFixture } from "./toolCatalogFixture";
import { manyStoryPhoneNumbers, storyPhoneNumbers, storyTelnyx } from "./phone-number-fixtures";
import { useMemo, useState } from "react";
import { createWebhookClient, type Webhook } from "./webhook-client";
import type { Meta, StoryObj } from "@storybook/react-vite";
import { expect, fireEvent, userEvent, waitFor, within } from "storybook/test";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { withStoryVoiceCatalog } from "./withStoryVoiceCatalog";
import { EditorPageState } from "./editor-page-state";
import type { EditorResult, EditorSnapshot } from "./editor-state";
import { EditorTheme } from "./EditorTheme";
import { reviewDocument, useReviewFixture, type ReviewScenario } from "./reviewFixtures";
import { FlowDialer } from "./FlowDialer";
import { dialerExample, useDialerFixture, type DialerScenario, type MicrophoneResponse } from "./dialerFixtures";
import { FlowEditor } from "./flow-editor";
import { pageSnapshot, type EditorScenario } from "./page-fixtures";
import "../admin.css";

import { setAgentModelMode } from "./agent-models";

function storyWebhooks(dataDestinations: Webhook[]) {
  return createWebhookClient("demo", "fixture", async () =>
    Response.json({ id: crypto.randomUUID() }, { status: 201 }), dataDestinations);

}

type Props = { review?: ReviewScenario; dialer?: DialerScenario; microphone?: MicrophoneResponse; dataDestinations?: Webhook[]; manyNumbers?: boolean; initialDocument?: EditorSnapshot["document"]; transferExample?: boolean; guardrailsExample?: boolean; guardrailMode?: "llm" | "speech_to_speech"; conversationLanguages?: string[]; theme: "dark" | "light"; scenario: EditorScenario; outcome?: EditorResult; firstOutcome?: EditorResult; pageStatus?: "loading" | "flow-error" | "catalog-error" };
// Adapted from Callpipe's flow_editor.stories: whole-page fixtures and real UI actions.
function FlowEditorStory({ review, dialer, microphone, dataDestinations, manyNumbers, initialDocument, theme, scenario, outcome, firstOutcome, pageStatus, conversationLanguages, transferExample, guardrailsExample, guardrailMode = "llm" }: Props) {
  const dialerDraft = useMemo(() => dialer ? initialDocument ?? dialerExample(dialer) : undefined, [dialer, initialDocument]);
  const reviewProps = useReviewFixture(review);
  const dialerProps = useDialerFixture(dialer, dialerDraft?.source, microphone);
  const { leaving, links } = useEditorStoryExit(demoTenant.key, theme);
  const [retried, setRetried] = useState(false);
  const [revision, setRevision] = useState(() => pageSnapshot(scenario).saved?.revision ?? 0);
  const webhooks = useMemo(() => dataDestinations && storyWebhooks(dataDestinations), [dataDestinations]);
  if (leaving) return null;
  const latestRevision = scenario === "historical" ? {
    href: `./iframe.html?id=vxpipe-console-flow-editor-page--default&viewMode=story&args=theme:${theme}`,
  } : undefined;
  const snapshot = pageSnapshot(scenario);
  if (dialerDraft) snapshot.document = dialerDraft;
  else if (initialDocument) snapshot.document = initialDocument;
  if (transferExample) {
    snapshot.document = setAgentModelMode(snapshot.document, "intake", guardrailMode);
    const { participants } = snapshot.document.source;
    participants.scheduling = { type: "agent", prompt: "Help the caller arrange a follow-up appointment. Confirm their preferred date and time, then repeat the booking details." };
    participants.billing = { type: "agent", prompt: "Help the caller with billing questions. Ask which appointment they are calling about before discussing their account." };
    if (participants.intake?.type === "agent") participants.intake.transfers = ["specialist", "scheduling"];
  }
  if (guardrailsExample) {
    const source = snapshot.document.source;
    source.schema_version = "20261128.01";
    source.defaults ??= { model_type: "llm", capabilities: {} };
    source.defaults.model_type ??= "llm";
    source.defaults.capabilities ??= {};
    source.defaults.capabilities.llm ??= { provider: "google", model: "gemini-2.5-flash" };
    source.defaults.capabilities.text_to_speech ??= { provider: "deepgram", model: "flux", options: { voice: "hannah" } };
    source.defaults.capabilities.speech_to_text ??= { provider: "morse_code", model: "morse" };
    source.defaults.capabilities.decisions ??= { provider: "openai", model: "gpt-6-luna" };
    const intake = source.participants.intake;
    if (intake?.type === "agent") intake.guardrails = {
      before_turn: [{ question: "Is the caller asking about their own account?", required_answer: "yes" }],
      after_turn: [{ question: "Does this response disclose another patient’s details?", required_answer: "no", probability_threshold: 0.75, response: "I can only discuss your own account." }],
      before_outgoing_transfer: [{ question: "Is the requested destination unrelated to the caller’s issue?", required_answer: "no", response: "Ask which department the caller needs." }],
    };
    const scheduling = source.participants.scheduling;
    if (scheduling?.type === "agent") scheduling.guardrails = {
      before_outgoing_transfer: [{ question: "Is the appointment reference missing?", required_answer: "yes" }],
    };
  }
  if (conversationLanguages) snapshot.document.source.conversation_languages = conversationLanguages;
  const preview = dialer && dialerProps(snapshot.document.source);
  const onEndTest = preview && ["connecting", "active", "ending"].includes(preview.phase) ? preview.onStop : undefined;
  const editor = <FlowEditor onEndTest={onEndTest} review={review ? reviewProps : undefined}
    renderWorkspace={dialer ? ({ source, draft, renderEditor }) =>
      <FlowDialer {...dialerProps(source)} draft={draft} theme={theme} flowName={source.name ?? "New flow"}
        {...(review ? { initialMode: "editor" as const } : {})} renderEditor={renderEditor} />
    : undefined} latestRevision={latestRevision} key={scenario} snapshot={snapshot} catalog={modelCatalogFixture} lookups={{ asteriskAccounts: [], phoneNumbers: manyNumbers ? manyStoryPhoneNumbers : storyPhoneNumbers, telephonyServices: scenario === "outgoing" ? [{ key: "office-phone", name: "Office phone", provider: "telnyx" as const }] : [storyTelnyx], credentialNames: { google: ["primary"] }, mcpIntegrations: ["calendar"], toolCatalog: { ...toolCatalogFixture, webhooks } }}
      {...links} onReload={async () => {
        const next = revision + 1;
        setRevision(next);
        return { ...pageSnapshot("default"), saved: { flowId: "appointments", revision: next, publishedRevision: null } };
      }}
      execute={async (request) => {
        if (dialer && request.action === "save") await new Promise(resolve => window.setTimeout(resolve, 650));
        if (firstOutcome && request.id === 1) return firstOutcome;
        if (outcome) return outcome;
        if (request.action === "publish") return { status: 200, revision: request.revision };
        const next = revision + 1; setRevision(next);
        return { status: 201, revision: next, flowId: "appointments" };
      }} />;
  return <EditorTheme theme={theme}>{pageStatus && !retried ? <EditorPageState status={pageStatus === "loading" ? "loading" : "error"} resource={pageStatus === "catalog-error" ? "catalog" : "flow"} backHref={links.backHref} onRetry={() => setRetried(true)} />
    : editor}</EditorTheme>;
}
const meta = { title: "Vxpipe/Console/Flow Editor/Page", component: FlowEditorStory, decorators: [withStoryVoiceCatalog], parameters: { layout: "fullscreen" }, args: { theme: "dark", scenario: "default" } } satisfies Meta<typeof FlowEditorStory>;
export default meta;
type Story = StoryObj<typeof meta>;

async function saveDraft(body: ReturnType<typeof within>) {
  await userEvent.click(body.getByRole("button", { name: "More actions" }));
  await userEvent.click(await body.findByRole("menuitem", { name: "Save as draft" }));
}

function actionStory(outcome: EditorResult, message: string, action: "Save as draft" | "Publish" = "Save as draft", scenario: EditorScenario = "default"): Story {
  return { args: { outcome, scenario }, play: async ({ canvasElement }) => {
    const body = within(canvasElement.ownerDocument.body);
    if (action === "Save as draft") await saveDraft(body);
    else await userEvent.click(body.getByRole("button", { name: action }));
    const notification = await body.findByLabelText("Notification");
    await expect(within(notification).getByText(message)).toBeVisible();
  } };
}
export const RecordingUnavailable = actionStory({
  status: 201, revision: 3, validationWarnings: [{ code: "recording_unavailable", path: ["media_policy", "record_audio"] }],
}, "Draft saved — recording requested but this installation cannot record new calls. The call will proceed without being recorded.");
export const Default: Story = { play: async ({ canvasElement }) => {
  const body = within(canvasElement.ownerDocument.body);
  await expect(body.getByRole("heading", { name: "New Patient Appointment Intake" })).toBeInTheDocument();
  await expect(body.getByRole("button", { name: "More actions" })).toBeEnabled();
} };
async function openPhoneConnection(canvasElement: HTMLElement) {
  const body = within(canvasElement.ownerDocument.body);
  await userEvent.click(await body.findByRole("button", { name: "Call settings" }));
  await userEvent.click(await body.findByRole("combobox", { name: "Incoming connection" }));
  await userEvent.click(await body.findByRole("option", { name: /Telnyx/ }));
  return body;
}

export const TelnyxPhoneNumbers: Story = { name: "Telnyx phone numbers", args: { manyNumbers: true }, play: async ({ canvasElement }) => {
  const body = await openPhoneConnection(canvasElement);
  const dialog = await body.findByRole("dialog", { name: "Telnyx phone connection" });
  const list = await body.findByRole("region", { name: "Phone number results" });
  await within(list).findByRole("radio", { name: /West Billing/ });
  const viewport = canvasElement.ownerDocument.documentElement;
  if (viewport.clientHeight >= 640) {
    const search = within(dialog).getByRole("textbox", { name: "Search phone numbers" });
    const assign = within(dialog).getByRole("button", { name: "Assign number" });
    const controls = () => [search.getBoundingClientRect().top, assign.getBoundingClientRect().top];
    const before = controls();
    list.scrollTop = list.scrollHeight;
    const after = controls();
    await expect(list.scrollTop).toBeGreaterThan(0);
    await expect(after).toEqual(before);
    await expect(dialog.scrollHeight).toBe(dialog.clientHeight);
    list.scrollTop = 0;
  }
  if (viewport.clientHeight >= 800 && viewport.clientWidth >= 768) {
    const row = within(list).getByText("Reception").closest("label")!;
    await expect(list.clientHeight).toBeGreaterThanOrEqual(row.offsetHeight * 8);
  }
} };

export const TelnyxPhoneConnection: Story = { name: "Telnyx phone connection", args: { manyNumbers: true }, play: async ({ canvasElement }) => {
  const body = await openPhoneConnection(canvasElement);
  const dropdown = await body.findByRole("combobox", { name: "Connection type" });
  await expect(dropdown).toHaveTextContent("WebSocket");
  await userEvent.click(dropdown);
  await waitFor(() => expect(body.getByRole("option", { name: "SIP: demoSupport" })).toBeVisible());
} };

const missingEntryVoice = pageSnapshot("default").document;
const { participants, defaults } = missingEntryVoice.source;
const ownVoice = defaults!.capabilities!.text_to_speech!;
for (const key of ["intake", "specialist"]) {
  const participant = participants[key]!;
  participant.capabilities = { ...participant.capabilities, text_to_speech: ownVoice };
}
delete defaults!.capabilities!.text_to_speech;
participants.__entry__ = { type: "entry", opening: { type: "text", text: "Welcome." } };

export const MissingEntryOpeningVoice: Story = { args: { initialDocument: missingEntryVoice } };
export const EntryOpensCallSettings: Story = { play: async ({ canvasElement }) => {
  const body = within(canvasElement.ownerDocument.body);
  const models = body.queryByRole("tab", { name: "Models" });
  if (models) await userEvent.click(models);
  await userEvent.click(await body.findByText("Entry", { exact: true }));
  await expect(body.findByRole("tab", { name: "Connection" })).resolves.toHaveAttribute("aria-selected", "true");
  await expect(body.getByRole("combobox", { name: "Handled by" })).toBeVisible();
  await expect(body.queryByRole("button", { name: "Agent JSON" })).not.toBeInTheDocument();
} };
export const Loading: Story = { args: { pageStatus: "loading" } };
export const LoadFailure: Story = { args: { pageStatus: "flow-error" } };
export const CatalogFailure: Story = { args: { pageStatus: "catalog-error" } };
export const NewFlow: Story = { args: { scenario: "new" } };
export const ClientValidationErrors: Story = { args: { scenario: "invalid" } };
export const SaveBlocked: Story = { args: { scenario: "invalid" }, play: async ({ canvasElement }) => {
  const body = within(canvasElement.ownerDocument.body); await saveDraft(body);
  await expect(body.getByText("Fix 2 issues before saving")).toBeVisible();
} };
export const Saved: Story = actionStory({ status: 201, revision: 4 }, "Draft saved");
export const Published: Story = actionStory({ status: 200, revision: 3 }, "Published", "Publish");
export const BackendFieldError: Story = actionStory({ status: 422, error: { code: "invalid_flow", path: ["participants", "intake", "prompt"], reason: "is required" } }, "Couldn't save: Agent intake › Prompt is required");
export const BackendUnmappedError: Story = actionStory({ status: 422, error: { code: "invalid_flow", path: ["future_field"], reason: "This field is not supported." } }, "Couldn't save: This field is not supported.");
export const NotPublishable: Story = actionStory({ status: 409, error: { code: "flow_not_publishable", path: ["participants", "intake", "prompt"], reason: "requires a supported configuration" } }, "Couldn't publish: Agent intake › Prompt requires a supported configuration", "Publish");
export const MissingCredential: Story = actionStory({ status: 422, error: { code: "provider_credential_unavailable", path: ["defaults", "capabilities", "llm"] } }, "No usable google credential for this tenant");
export const ProviderForbidden: Story = actionStory({ status: 403, error: { code: "provider_service_forbidden", path: ["defaults", "capabilities", "llm"] } }, "This tenant can't use google");
export const MissingCallerId: Story = actionStory({ status: 422, error: { code: "telephony_caller_id_missing", path: ["participants", "caller", "connection"] } }, "office-phone has no outbound caller ID number", "Save as draft", "outgoing");
export const InvalidPhoneRoute: Story = actionStory({ status: 422, error: { code: "invalid_telephony_route", path: ["participants", "caller", "connection"] } }, "The phone number isn't routable through office-phone", "Save as draft", "outgoing");
export const PrivateMaterial: Story = actionStory({ status: 422, error: { code: "private_flow_material", path: ["defaults", "capabilities", "llm", "provider_options"] } }, "Remove credentials or secrets from Call settings › Language model");
export const RevisionConflict: Story = actionStory({ status: 409, error: { code: "revision_conflict" } }, "This flow changed while saving. Reload to see the latest revision");
export const NotFound: Story = actionStory({ status: 404, error: { code: "flow_not_found" } }, "This flow no longer exists");
export const AuthoringForbidden: Story = actionStory({ status: 403, error: { code: "authoring_forbidden" } }, "You don't have permission to change flows");
export const SessionExpired: Story = actionStory({ status: 401 }, "Your session expired. Changes in this tab are kept until you leave the page");
export const InvalidRequest: Story = actionStory({ status: 400, error: { code: "invalid_request" } }, "Couldn't save: the editor sent an invalid request");
export const Unavailable: Story = actionStory({ status: 503, error: { code: "flow_authoring_unavailable" } }, "Couldn't save. Try again");
export const NetworkFailure: Story = actionStory({}, "Couldn't save. Try again");
export const PublishedRevision: Story = { args: { scenario: "published" } };
export const OutgoingCall: Story = { args: { scenario: "outgoing" } };
export const HistoricalRevision: Story = { args: { scenario: "historical" }, play: async ({ canvasElement }) => {
  const canvas = within(canvasElement);
  await expect(canvas.getByText("Viewing revision 1. This saved revision is read-only.")).toBeVisible();
  await expect(canvas.getByRole("button", { name: "Publish" })).toBeDisabled();
  await expect(canvas.getByRole("link", { name: "Continue editing latest revision" })).toBeVisible();
} };
export const NarrowViewport: Story = { globals: { viewport: { value: "mobile1", isRotated: false } } };
export const LargeIntegers: Story = { args: { scenario: "large-integers" } };
export const LongContent: Story = { args: { scenario: "long" } };
export const AddParticipant: Story = { name: "Add agent", play: async ({ canvasElement }) => {
  const body = within(canvasElement.ownerDocument.body); await userEvent.click(body.getByRole("button", { name: "Add agent" }));
  await expect(body.getByRole("textbox", { name: "Agent name" })).toHaveValue("Agent");
} };
export const RenameParticipant: Story = { name: "Rename agent", play: async ({ canvasElement }) => {
  const body = within(canvasElement.ownerDocument.body); await userEvent.click(body.getByRole("button", { name: "Add agent" }));
  const name = body.getByRole("textbox", { name: "Agent name" }); await userEvent.clear(name); await userEvent.type(name, "Assistant"); await userEvent.tab();
  await expect(body.getByRole("textbox", { name: "Agent name" })).toHaveValue("Assistant");
} };
const transferFlow = pageSnapshot("default").document;
transferFlow.source.name = "Reception and sales";
transferFlow.source.participants.intake = {
  type: "agent", name: "Reception", transfers: ["sales", "specialist"],
  prompt: "Greet callers and ask how you can help. Route pricing questions to Sales and existing customers to Support.",
};
transferFlow.source.participants.sales = {
  type: "agent", name: "Sales", transfers: ["specialist", "intake"],
  prompt: "Discuss pricing and transfer existing customers to Support. Return callers to Reception if they have other questions.",
};
transferFlow.source.participants.specialist!.name = "Support";

const branches = structuredClone(transferFlow);
branches.source.participants.billing = {
  type: "agent", name: "Billing",
  prompt: "Help the caller understand their invoice. Ask which payment they want to discuss before checking the account.",
};
branches.source.participants.training = {
  type: "agent", name: "Training",
  prompt: "Practice answering general questions about our services with new staff. Never ask for personal information.",
};
if (branches.source.participants.intake?.type === "agent") branches.source.participants.intake.transfers = ["sales", "specialist", "billing"];
if (branches.source.participants.sales?.type === "agent") branches.source.participants.sales.transfers = ["billing"];

async function checkTransferPath(canvasElement: HTMLElement, label: string) {
  const cards = Array.from(canvasElement.querySelectorAll(".react-flow__node"), node => node.getBoundingClientRect());
  const path = within(canvasElement).getByLabelText(label).querySelector<SVGPathElement>(".react-flow__edge-path")!;
  const matrix = path.getScreenCTM()!;
  const length = path.getTotalLength();
  const crossesCard = Array.from({ length: 39 }, (_, i) =>
    path.getPointAtLength(length * (i + 1) / 40).matrixTransform(matrix)
  ).some(p => cards.some(r => p.x > r.left && p.x < r.right && p.y > r.top && p.y < r.bottom));
  await expect(crossesCard, label).toBe(false);
}

export const TransferOverview: Story = {
  args: { initialDocument: branches, theme: "light" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await canvas.findByLabelText("Transfer from Reception to Billing");
    const bounds = (name: string) => canvas.getByText(name, { selector: "[data-flow-node-title-row] > div" })
      .closest(".react-flow__node")!.getBoundingClientRect();
    const area = canvasElement.querySelector("[data-flow-editor-canvas]")!.getBoundingClientRect();
    await waitFor(() => {
      expect(bounds("Reception").bottom).toBeLessThan(bounds("Sales").top);
      expect(bounds("Sales").left).toBeGreaterThanOrEqual(area.left);
      expect(bounds("Sales").top).toBe(bounds("Support").top);
      expect(bounds("Support").top).toBe(bounds("Billing").top);
      expect(bounds("Billing").right).toBeLessThan(bounds("Training").left);
      expect(bounds("Training").right).toBeLessThanOrEqual(area.right);
    });
    await checkTransferPath(canvasElement, "Transfer from Sales to Billing");
  },
};

export const TransferFocus: Story = {
  args: { initialDocument: transferFlow, theme: "light" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const body = within(canvasElement.ownerDocument.body);
    async function select(name: string) {
      await userEvent.click(canvas.getByText(name, { selector: "[data-flow-node-title-row] > div" }));
      const close = body.queryByRole("button", { name: "Close" });
      if (close) {
        await userEvent.click(close);
        await waitFor(() => expect(body.queryByRole("dialog")).toBeNull());
      }
    }

    await expect(await canvas.findByLabelText("Transfer from Sales to Support")).toBeVisible();
    await select("Reception");
    await expect(canvas.queryByLabelText("Transfer from Sales to Support")).toBeNull();
    await expect(canvas.getByLabelText("Transfer from Reception to Sales")).toHaveTextContent("outgoing");
    await select("Sales");
    await expect(canvas.getByLabelText("Transfer from Reception to Sales")).toHaveTextContent("incoming");
    await expect(canvas.getByLabelText("Transfer from Sales to Support")).toHaveTextContent("outgoing");
    await expect(canvas.queryByLabelText("Transfer from Reception to Support")).toBeNull();
    await expect(canvas.getByLabelText("Entry to Reception")).toBeVisible();
    await checkTransferPath(canvasElement, "Transfer from Sales to Support");
    await checkTransferPath(canvasElement, "Transfer from Sales to Reception");
  },
};

const unlinked = structuredClone(transferFlow);
unlinked.source.name = "Parts and service";
delete unlinked.source.participants.sales;
delete unlinked.source.participants.specialist;
unlinked.source.participants.intake = {
  type: "agent", name: "Reception", prompt: "Greet callers and ask about the service they need. Check the vehicle details before discussing the available appointments.",
};
unlinked.source.participants.a = {
  type: "agent", name: "A · Accounts", prompt: "Help with billing and explain invoice charges. Transfer questions about workshop repairs to Customer service.", transfers: ["c"],
};
unlinked.source.participants.b = {
  type: "agent", name: "B · Bookings", prompt: "Ask the caller which day and time would work for an appointment, then confirm the vehicle details and their preferred location.",
};
unlinked.source.participants.c = {
  type: "agent", name: "C · Customer service", prompt: "Ask for the repair number and explain how to track the job. Help arrange a replacement if the part cannot be repaired.",
};

export const TransferCrossing: Story = {
  name: "Transfer past a third card",
  args: { initialDocument: unlinked, theme: "light" },
  play: async ({ canvasElement }) => {
    const label = "Transfer from A · Accounts to C · Customer service";
    await expect(await within(canvasElement).findByLabelText(label)).toBeVisible();
    await checkTransferPath(canvasElement, label);
  },
};

const returnTransfer = structuredClone(unlinked);
if (returnTransfer.source.participants.c?.type === "agent") returnTransfer.source.participants.c.transfers = ["a"];
if (returnTransfer.source.participants.b?.type === "agent") returnTransfer.source.participants.b.transfers = ["c"];

export const TransferOutsideEntry: Story = {
  name: "Shared destination outside Entry",
  args: { initialDocument: returnTransfer, theme: "light" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const body = within(canvasElement.ownerDocument.body);
    const incoming = "Transfer from A · Accounts to C · Customer service";
    const outgoing = "Transfer from C · Customer service to A · Accounts";
    await canvas.findByLabelText(incoming);
    await userEvent.click(canvas.getByText("C · Customer service", { selector: "[data-flow-node-title-row] > div" }));
    const close = body.queryByRole("button", { name: "Close" });
    if (close) {
      await userEvent.click(close);
      await waitFor(() => expect(body.queryByRole("dialog")).toBeNull());
    }
    await expect(canvas.getByLabelText(incoming)).toHaveTextContent("incoming");
    await expect(canvas.getByLabelText(outgoing)).toHaveTextContent("outgoing");
    await checkTransferPath(canvasElement, incoming);
    await checkTransferPath(canvasElement, outgoing);
    await checkTransferPath(canvasElement, "Transfer from B · Bookings to C · Customer service");
  },
};

const parallelTransfers = structuredClone(unlinked);
parallelTransfers.source.participants.d = {
  type: "agent", name: "D · Dispatch", prompt: "Check when the vehicle will be ready and agree a pickup time with the caller. Confirm the address and contact information.",
};
parallelTransfers.source.participants.e = {
  type: "agent", name: "E · Estimates", prompt: "Review the proposed repairs with the caller and prepare an estimate. Ask for approval before any additional work starts.",
};
parallelTransfers.source.participants.sales = {
  type: "agent", name: "Sales", prompt: "Ask what the customer is shopping for and help them choose a product. For an unrelated request, return to Reception.", transfers: ["intake"],
};
for (const [source, target] of [["a", "e"], ["b", "d"], ["intake", "sales"]] as const) {
  const agent = parallelTransfers.source.participants[source];
  if (agent?.type === "agent") agent.transfers = [target];
}

export const TransferParallel: Story = {
  name: "Two transfers past the same card",
  args: { initialDocument: parallelTransfers, theme: "light" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const outer = "Transfer from A · Accounts to E · Estimates";
    const inner = "Transfer from B · Bookings to D · Dispatch";
    const returning = "Transfer from Sales to Reception";
    const edges = await Promise.all([outer, inner, returning].map(label => canvas.findByLabelText(label)));
    await waitFor(() => {
      const paths = edges.map(edge => edge.querySelector<SVGPathElement>(".react-flow__edge-path")!.getBoundingClientRect());
      const labels = edges.map(edge => edge.querySelector(".react-flow__edge-textwrapper rect")!.getBoundingClientRect());
      const cards = Array.from(canvasElement.querySelectorAll(".react-flow__node"), node => node.getBoundingClientRect());
      for (const [index, label] of labels.entries()) {
        const path = edges[index]!.querySelector<SVGPathElement>(".react-flow__edge-path")!;
        const point = new DOMPoint(label.x + label.width / 2, label.y + label.height / 2);
        expect(path.isPointInStroke(point.matrixTransform(path.getScreenCTM()!.inverse()))).toBe(true);
        expect(cards.some(card => label.left < card.right && label.right > card.left &&
          label.top < card.bottom && label.bottom > card.top)).toBe(false);
      }
      expect(paths[2]!.right).toBeLessThan(paths[0]!.left);
      expect(paths[0]!.left).toBeLessThan(paths[1]!.left);
      expect(labels[0]!.bottom).toBeLessThan(labels[1]!.top);
    });
    await checkTransferPath(canvasElement, returning);
    await checkTransferPath(canvasElement, outer);
    await checkTransferPath(canvasElement, inner);
  },
};

async function openFlowJson(body: ReturnType<typeof within>) {
  await userEvent.click(body.getByRole("button", { name: "More actions" }));
  await userEvent.click(await body.findByRole("menuitem", { name: "JSON editor" }));
  return await body.findByRole("textbox", { name: "Flow JSON" }) as HTMLTextAreaElement;
}

const serviceDesk = structuredClone(unlinked);
delete serviceDesk.source.call_variables;
delete serviceDesk.source.participants.a;
delete serviceDesk.source.participants.b;
delete serviceDesk.source.participants.c;
serviceDesk.source.participants.repairs = {
  type: "agent", name: "Repairs", prompt: "Ask the caller which part needs attention and what symptoms they have noticed. Offer to arrange a workshop appointment.",
};

export const DuplicateAgentKey: Story = {
  args: { initialDocument: serviceDesk, theme: "light" },
  play: async ({ canvasElement }) => {
    const body = within(canvasElement.ownerDocument.body);
    const field = await openFlowJson(body);
    const repairs = JSON.stringify(serviceDesk.source.participants.repairs, null, 2).replaceAll("\n", "\n    ");
    const value = field.value.replace('"repairs":', `"repairs": ${repairs},\n    "repairs":`);
    await fireEvent.change(field, { target: { value } });
    await userEvent.click(body.getByRole("button", { name: "Apply JSON" }));
    await expect(await body.findByRole("alert")).toHaveTextContent("Duplicate JSON key “repairs” on line");
    await expect(field).toHaveValue(value);
    field.scrollTop = field.scrollHeight;
  },
};

export const RestoredAgentKey: Story = {
  args: { initialDocument: serviceDesk, theme: "light" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const body = within(canvasElement.ownerDocument.body);
    const field = await openFlowJson(body);
    const source = structuredClone(serviceDesk.source);
    const title = (name: string) => canvas.queryByText(name, { selector: "[data-flow-node-title-row] > div" });
    async function apply() {
      await fireEvent.change(field, { target: { value: JSON.stringify(source, null, 2) } });
      await userEvent.click(body.getByRole("button", { name: "Apply JSON" }));
    }
    delete source.participants.repairs;
    await apply();
    await waitFor(() => expect(title("Repairs")).toBeNull());
    source.participants.billing = {
      type: "agent", name: "Billing", prompt: "Ask the caller which invoice they want to discuss and explain the charges. Check whether they need a copy of the receipt.",
    };
    await apply();
    await waitFor(() => expect(title("Billing")).toBeVisible());
    source.participants.repairs = serviceDesk.source.participants.repairs!;
    await apply();
    await waitFor(() => expect(title("Repairs")).toBeVisible());
    await userEvent.click(body.getByRole("button", { name: "Close" }));
    const card = (name: string) => title(name)!.closest(".react-flow__node")!.getBoundingClientRect();
    await waitFor(() => expect(card("Billing").bottom).toBeLessThan(card("Repairs").top));
  },
};

export const DrawTransfer: Story = { play: async ({ canvasElement }) => {
  const body = within(canvasElement.ownerDocument.body); await userEvent.click(body.getByRole("button", { name: "Add agent" }));
  const close = body.queryByRole("button", { name: "Close" });
  if (close) { await userEvent.click(close); await waitFor(() => expect(body.queryByRole("dialog")).not.toBeInTheDocument()); }
  await userEvent.click(body.getByLabelText("Transfer from intake")); await userEvent.click(body.getByLabelText("Transfer to Agent"));
  await userEvent.click(await body.findByRole("button", { name: "More actions" }));
  await userEvent.click(await body.findByRole("menuitem", { name: "JSON editor" }));
  await waitFor(() => {
    const source = JSON.parse((body.getByRole("textbox", { name: "Flow JSON" }) as HTMLTextAreaElement).value);
    expect(source.participants.intake.transfers).toContain("p1");
  });
} };
export const ShowBackendField: Story = { ...BackendFieldError, play: async (context) => {
  await BackendFieldError.play?.(context);
  const body = within(context.canvasElement.ownerDocument.body); await userEvent.click(body.getByRole("button", { name: "Show" }));
  await waitFor(() => expect(body.getByRole("textbox", { name: "Prompt" })).toHaveFocus());
} };
export const IssuesList: Story = { args: { scenario: "invalid" }, play: async ({ canvasElement }) => {
  const body = within(canvasElement.ownerDocument.body); await userEvent.click(body.getByRole("button", { name: "2 issues" }));
  await expect(body.getByRole("region", { name: "Flow review" })).toBeVisible();
} };

export const InvalidAgentReplyConfiguration: Story = actionStory({ status: 422, error: {
  code: "unsupported_call_plan", path: ["participants", "intake", "capabilities", "llm", "model"],
  reason: "The agent reply configuration could not be validated. Review the highlighted settings.",
} }, "Couldn't save: Agent intake › Language model The agent reply configuration could not be validated. Review the highlighted settings.");

import { libraryPhones } from "./library-phones-fixture";

export const HumanFirst: Story = {
  args: { theme: "light", initialDocument: libraryPhones("second", false) },
  play: async ({ canvasElement }) => {
    await expect(within(canvasElement).findByText("Backup librarian · 15s")).resolves.toBeVisible();
    await waitFor(() => expect(canvasElement.querySelector('[data-id="$entry-backup"]')).toHaveAttribute("aria-label", "If unanswered, call Backup librarian"));
  },
};

function dialerStory(dialer: DialerScenario, action: string, enabled = true, service: "web" | "telnyx" = "telnyx"): Story {
  return {
    args: { dialer, theme: "light", initialDocument: dialerExample(dialer, service), scenario: dialer === "unsupported" ? "outgoing" : "default" },
    argTypes: { theme: { control: "inline-radio", options: ["light", "dark"] } },
    parameters: { controls: { include: ["theme"] } },
    play: async ({ canvasElement }) => {
      const canvas = within(canvasElement);
      const button = canvas.getByRole("button", { name: action });
      if (enabled) await expect(button).toBeEnabled();
      else await expect(button).toBeDisabled();
      if (dialer === "editor") {
        await expect(canvas.queryByRole("button", { name: /issues/ })).toBeNull();
        const publish = canvas.getByRole("button", { name: "Publish" });
        const firstFrame = new Promise<boolean>(resolve => {
          button.addEventListener("click", () => requestAnimationFrame(() => {
            resolve(publish.checkVisibility({ opacityProperty: true, visibilityProperty: true }));
          }), { once: true });
        });
        await userEvent.click(button);
        await expect(await firstFrame).toBe(false);
        const back = await canvas.findByRole("button", { name: "Editor" });
        await waitFor(() => expect(back).toHaveFocus());
        await userEvent.keyboard("{Enter}");
        await waitFor(() => expect(button).toHaveFocus());
        button.blur();
        return;
      }
      const heading = canvasElement.querySelector(".dialer-connection");
      if (dialer === "unsupported") await expect(heading).toBeNull();
      else await expect(heading).toHaveTextContent(service === "web" ? "WebRTC" : "+1234567890");
      await expect(canvas.getByRole("region", { name: "Call details" })).toBeVisible();
      const controls = canvas.getByRole("complementary", { name: "Caller controls" });
      await expect(controls.querySelectorAll('[aria-label^="Key "]')).toHaveLength(12);
      if (dialer === "active") {
        await expect(canvas.getByText(/Keypad press 1 by Caller/)).toBeVisible();
        const mute = canvas.getByRole("button", { name: "Mute microphone" });
        await userEvent.click(mute);
        await expect(mute).toHaveAccessibleName("Unmute microphone");
        await userEvent.click(mute);
      }
      if (dialer === "loading") {
        await expect(canvas.getByText("Loading call details…")).toBeVisible();
        await expect(canvas.getByRole("button", { name: "Key 1" })).toBeEnabled();
      }
      if (dialer === "incomplete") {
        await expect(canvas.getByRole("button", { name: "Partial history, Incomplete usage" })).toBeVisible();
        await expect(canvas.getByText("The menu changed before the key arrived")).toBeVisible();
      }
      if (dialer === "previous") await expect(canvas.getByText("Previous call")).toBeVisible();
      if (dialer === "ended") await expect(canvas.getByText("Call ended")).toBeVisible();
    },
  };
}

export const DialerFromEditor = dialerStory("editor", "Dialer");
export const DialerLiveInEditor: Story = {
  ...dialerStory("active", "End call"),
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.click(canvas.getByRole("button", { name: "Editor" }));
    const dialer = await canvas.findByRole("button", { name: "Dialer" });
    await expect(dialer).toHaveTextContent("Live");
    await expect(canvas.getByRole("button", { name: "Mute microphone" })).toBeEnabled();
    await expect(canvas.getByRole("button", { name: "End call" })).toBeEnabled();
  },
};
export const DialerReady = dialerStory("ready", "Start call");
async function openDraftPrompt(canvasElement: HTMLElement, name: "Start call" | "Call again") {
  await userEvent.click(within(canvasElement).getByRole("button", { name }));
  const page = within(canvasElement.ownerDocument.body);
  const dialog = within(await page.findByRole("alertdialog", { name: "Save draft before calling?" }));
  await expect(dialog.getByRole("button", { name: "Cancel" })).toHaveFocus();
  const confirm = dialog.getByRole("button", { name: "Save draft & Proceed" });
  await expect(confirm).toBeEnabled();
  return confirm;
}

export const DialerSaveAndCall: Story = {
  ...DialerReady, args: { ...DialerReady.args, scenario: "new" },
  play: async ({ canvasElement }) => { await openDraftPrompt(canvasElement, "Start call"); },
};
export const DialerSaveAndCallAgain: Story = {
  ...DialerReady, args: { ...DialerReady.args, scenario: "new", dialer: "ended" },
  play: async ({ canvasElement }) => { await openDraftPrompt(canvasElement, "Call again"); },
};
export const DialerSaveFailed: Story = {
  ...DialerReady, args: { ...DialerReady.args, scenario: "new", firstOutcome: { status: 503 } },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.click(await openDraftPrompt(canvasElement, "Start call"));
    await expect(canvas.getByRole("button", { name: "Saving draft…" })).toBeDisabled();
    await expect(await canvas.findByRole("alert", {}, { timeout: 3000 })).toHaveTextContent("Couldn't save. Try again");
    await expect(canvas.getByRole("button", { name: "Start call" })).toBeEnabled();
  },
};
export const DialerWebRTC = dialerStory("ready", "Start call", true, "web");
export const DialerPreviousCall = dialerStory("previous", "Start call");
export const DialerConnecting = dialerStory("connecting", "Cancel");
export const DialerLoadingDetails = dialerStory("loading", "End call");
export const DialerActive = dialerStory("active", "End call");
export const DialerEnding = dialerStory("ending", "Ending…", false);
export const DialerEnded = dialerStory("ended", "Call again");
export const DialerReconnecting = dialerStory("reconnecting", "End call");
export const DialerKeyUnconfirmed = dialerStory("unconfirmed", "End call");
export const DialerMicrophonePrompt: Story = {
  ...DialerReady,
  args: { ...DialerReady.args, microphone: "Waiting" },
  argTypes: {
    ...DialerReady.argTypes,
    microphone: { name: "Browser response", control: "inline-radio", options: ["Waiting", "Allow", "Block"] },
  },
  parameters: { controls: { include: ["theme", "Browser response"] } },
  play: async ({ canvasElement, args }) => {
    if (args.microphone !== "Waiting") return;
    const canvas = within(canvasElement);
    await userEvent.click(canvas.getByRole("button", { name: "Start call" }));
    await expect(canvas.getByText("Waiting for microphone access")).toBeVisible();
    await expect(canvas.getByRole("button", { name: "Cancel" })).toBeEnabled();
    await expect(canvasElement.querySelectorAll('.dialer-keys button:disabled')).toHaveLength(12);
  },
};
export const DialerMicrophoneBlocked = dialerStory("microphone", "Start call");
export const DialerPermissionDenied = dialerStory("denied", "Start call", false);
export const DialerUnsupportedFlow = dialerStory("unsupported", "Start call", false);
export const DialerBrowserStaff = dialerStory("staff", "Start call", false);
export const DialerMissingMicrophone = dialerStory("device", "Start call");
export const DialerOtherTab = dialerStory("occupied", "Start call");
export const DialerExpired = dialerStory("expired", "Start call");
export const DialerConflict = dialerStory("conflict", "Start call", false);
export const DialerIncomplete = dialerStory("incomplete", "Call again");
export const DialerInterrupted = dialerStory("interrupted", "End call");
export const DialerEnableSound: Story = {
  ...dialerStory("playback", "End call"),
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByRole("button", { name: "Enable sound" })).toBeEnabled();
    await expect(canvas.getByRole("button", { name: "Key 1" })).toBeEnabled();
    await expect(canvas.getByRole("alert")).toHaveTextContent("The call continues");
  },
};
export const DialerLeaveCall: Story = {
  ...dialerStory("active", "End call"),
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.click(canvas.getByRole("button", { name: "Editor" }));
    await userEvent.click(canvas.getByRole("link", { name: "Back to flows" }));
    await expect(await within(canvasElement.ownerDocument.body).findByRole("alertdialog")).toHaveTextContent("End call and leave");
  },
};

function reviewStory(review: ReviewScenario): Story {
  return {
    args: { review, theme: "light", dialer: review === "live" ? "active" : "editor", initialDocument: reviewDocument(review) },
  };
}

export const ReviewOverview: Story = {
  ...reviewStory("overview"),
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const review = within(await canvas.findByRole("region", { name: "Flow review" }));
    await expect(review.getByText("Choose a caller ID (Call from) for this transfer.")).toBeVisible();
    await expect(review.getByText("Recording pauses for everyone")).toBeVisible();
    await expect(review.getByText(/Billing, Scheduling, and Support need it/)).toBeVisible();
  },
};
export const ReviewFromEditor: Story = reviewStory("editor");
export const ReviewCostAnalysis: Story = {
  name: "Review Cost Preview",
  ...reviewStory("cost"),
  play: async ({ canvasElement }) => {
    const review = within(await within(canvasElement).findByRole("region", { name: "Flow review" }));
    await expect(review.getByRole("heading", { name: "Estimated AI cost" })).toBeVisible();
    await expect(review.getByText("$0.20 - $0.25/min")).toBeVisible();
    await expect(review.getByText("Speech-to-speech (STS)")).toBeVisible();
    await expect(review.getByRole("row", { name: /Eleven Flash v2.5/ })).toHaveTextContent("Scheduling, Support");
  },
};

async function checkPricePairs(canvas: HTMLElement) {
  const page = within(canvas);
  const periods = page.getAllByRole("term");
  const prices = page.getAllByRole("definition");
  await expect(prices).toHaveLength(periods.length);
  for (const [i, period] of periods.entries()) {
    const label = period.getBoundingClientRect();
    const price = prices[i].getBoundingClientRect();
    await expect(price.top).toBeCloseTo(label.top, 0);
    await expect(price.left).toBeGreaterThan(label.right);
    await expect(price.left - label.right).toBeLessThanOrEqual(18);
  }
  await expect(canvas.scrollWidth).toBeLessThanOrEqual(canvas.clientWidth);
}

export const ReviewPeakPrices: Story = {
  ...reviewStory("peak"),
  play: async ({ canvasElement }) => {
    const page = within(canvasElement);
    const row = await page.findByRole("row", { name: /DeepSeek/ });
    await expect(page.getByText("$0.19 - $0.25/min")).toBeVisible();
    await expect(page.getByText("Lower when Billing speaks most, higher when Scheduling does.")).toBeVisible();
    await expect(page.getByText("Off-peak rate")).toBeVisible();
    await expect(page.getByText("Peak rate")).toBeVisible();
    await expect(row).toHaveTextContent("$0.30 in · $1.20 out");
    await expect(row).toHaveTextContent("Mon–Fri 01:00–04:00 and 06:00–10:00 UTC");
    await expect(row).toHaveTextContent("Except public holidays in China");
    const provider = canvasElement.ownerDocument.createRange();
    provider.selectNodeContents(page.getByText("Fish Audio"));
    await expect(provider.getClientRects()).toHaveLength(1);
    await checkPricePairs(canvasElement);
  },
};
export const ReviewDatedPrices: Story = {
  ...reviewStory("dated"),
  play: async ({ canvasElement }) => {
    const page = within(canvasElement);
    await expect(await page.findByRole("row", { name: /Gemini/ })).toHaveTextContent("Before Jan 1, 2027");
    await expect(page.getByRole("row", { name: /Jev/ })).toHaveTextContent("From Jan 1, 2027");
    await checkPricePairs(canvasElement);
  },
};
export const ReviewEffectivePrices: Story = {
  ...reviewStory("effective"),
  play: async ({ canvasElement }) => {
    const page = within(canvasElement);
    await expect(await page.findByRole("row", { name: /Gemini/ })).toHaveTextContent("$1.50 in · $7.50 out / 1M tokens");
    await expect(page.getByRole("row", { name: /Jev/ })).toHaveTextContent("$0.042 in · $0.00 out / 1M tokens");
    await expect(page.queryByText(/Before Jan|From Jan/)).toBeNull();
  },
};
export const ReviewMonthlyPrices: Story = {
  name: "Review Monthly Prices (Illustrative)",
  ...reviewStory("monthly"),
  play: async ({ canvasElement }) => {
    await expect(await within(canvasElement).findByText(/1st and 15th of each month/)).toBeVisible();
    await checkPricePairs(canvasElement);
  },
};
export const ReviewVariablePrices: Story = {
  ...reviewStory("variable"),
  play: async ({ canvasElement }) => {
    const page = within(canvasElement);
    await expect(await page.findByText("Price varies")).toBeVisible();
    await expect(page.getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
  },
};
export const ReviewPartialEstimate: Story = {
  ...reviewStory("partial"),
  play: async ({ canvasElement }) => {
    const table = within(await within(canvasElement).findByRole("table", { name: "Model pricing" }));
    await expect(table.getByRole("row", { name: /Eleven Flash v2.5/ })).toHaveTextContent("Unknown");
    await expect(table.getByRole("row", { name: /Jev/ })).toHaveTextContent("$0.042 in · Unknown out / 1M tokens");
    await expect(within(canvasElement).getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
    await expect(within(canvasElement).queryByText("Estimated AI cost")).toBeNull();
    await expect(table.getByRole("row", { name: /Gemini 2.5 Flash/ })).toHaveTextContent("$2.00 in");
  },
};
export const ReviewUnknownModel: Story = {
  ...reviewStory("unknown"),
  play: async ({ canvasElement }) => {
    const row = await within(canvasElement).findByRole("row", { name: /retired\/scheduler-v1/ });
    await expect(row).toHaveTextContent("Scheduling");
    await expect(within(row).getByRole("cell", { name: "Unknown OpenAI retired/scheduler-v1" })).toBeVisible();
    await expect(within(row).getByRole("cell", { name: "Unknown" })).toBeVisible();
  },
};
export const ReviewPricesUnavailable: Story = {
  ...reviewStory("noPrices"),
  play: async ({ canvasElement }) => {
    const page = within(canvasElement);
    const heading = await page.findByRole("heading", { name: "Estimate unavailable" });
    await expect(heading.nextElementSibling).toHaveTextContent("Model prices are not available yet.");
    await expect(page.queryByText("Estimated AI cost")).toBeNull();
    await expect(page.getByRole("row", { name: /Gemini 2.5 Flash/ })).toHaveTextContent("Unknown");
  },
};
export const ReviewSpeechPricesUnavailable: Story = {
  ...reviewStory("noSpeechPrices"),
  play: async ({ canvasElement }) => {
    const table = within(await within(canvasElement).findByRole("table", { name: "Model pricing" }));
    await expect(table.getByRole("row", { name: /Flux General English/ })).toHaveTextContent("Unknown");
    await expect(table.getByRole("row", { name: /Jev/ })).toHaveTextContent("$0.042 in");
  },
};
export const ReviewFreeModels: Story = {
  ...reviewStory("free"),
  play: async ({ canvasElement }) => {
    const page = within(canvasElement);
    await expect(await page.findByText("$0.00/min")).toBeVisible();
    await expect(page.getByRole("heading", { name: "Estimated AI cost" })).toBeVisible();
    await expect(page.getAllByText("$0.00 / min")).toHaveLength(2);
  },
};
export const ReviewOptionalStt: Story = {
  ...reviewStory("optional"),
  play: async ({ canvasElement }) => {
    const review = within(await within(canvasElement).findByRole("region", { name: "Flow review" }));
    await expect(review.getByRole("tab", { name: "Warnings 0" })).toBeVisible();
    await expect(review.queryByText("Caller transcription")).toBeNull();
  },
};
export const ReviewMissingStt: Story = {
  ...reviewStory("missing"),
  play: async ({ canvasElement }) => {
    const review = within(await within(canvasElement).findByRole("region", { name: "Flow review" }));
    await expect(review.getByText(/Speech-to-text model is required for Caller/)).toBeVisible();
    const sidebar = within(review.getByRole("complementary", { name: "Call summary" }));
    await expect(sidebar.getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
    await expect(sidebar.queryByText("Estimated AI cost")).toBeNull();
    await expect(review.getByRole("tab", { name: "Warnings 0" })).toBeVisible();
  },
};
export const ReviewChecking: Story = reviewStory("loading");
export const ReviewUnavailable: Story = reviewStory("failure");
export const ReviewReadOnly: Story = reviewStory("readonly");
export const ReviewRecording: Story = reviewStory("recording");
export const ReviewLive: Story = reviewStory("live");
export const ReviewRejection: Story = {
  args: { ...reviewStory("rejection").args, firstOutcome: { status: 422,
    error: { code: "flow_not_publishable", validationErrors: [
      { code: "invalid_flow", path: ["participants", "billing", "prompt"], reason: "Explain when Billing should transfer the call." },
      { code: "invalid_flow", path: ["participants", "billing", "prompt"], reason: "Include how Billing confirms the caller’s identity." },
      { code: "provider_credential_unavailable", path: ["defaults", "capabilities", "llm"], reason: "The selected service is unavailable." },
      { code: "unsupported_call_plan", path: ["custom_action"], reason: "Check the unsupported action in the flow source." },
    ] } } },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await saveDraft(within(canvasElement.ownerDocument.body));
    await userEvent.click(await canvas.findByRole("button", { name: "4 issues" }, { timeout: 5000 }));
    await expect(await canvas.findByRole("tab", { name: "Errors 4" })).toHaveAttribute("aria-selected", "true");
  },
};

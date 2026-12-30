import { useState, type ReactNode } from "react";
import type { Meta, StoryObj } from "@storybook/react-vite";
import { expect, userEvent, waitFor, within } from "storybook/test";
import { ReactFlow } from "@xyflow/react";
import { FlowNode } from "./flow-node";
import { canvasGraph } from "./flow-layout";
import { editorStoryFixture as editorFixture } from "./editorFixtures";
import editor from "./flow_editor.stories";
import { agent } from "./edits";
import { pageSnapshot } from "./page-fixtures";
import { adminStoryHref } from "../adminStoryHref";
import { adminStoryPath } from "../adminStoryRoute";
import { demoTenant } from "../flowFixtures";
import { EditorTheme } from "./EditorTheme";
import { FlowEditorHeader, FlowNameDialog } from "./editor-header";
import { FlowDialer } from "./FlowDialer";
import { useDialerFixture } from "./dialerFixtures";
import { FlowReview } from "./FlowReview";
import { reviewDocument, useReviewFixture } from "./reviewFixtures";
import { FlowEditorToolbar } from "./editor-toolbar";
import "../admin.css";

// Adapted from the committed Callpipe component stories. Inspector stories follow
// their respective inspector adaptations; excluded feature stories are omitted.
function StoryProviders({ children }: { children: ReactNode }) {
  return <EditorTheme><div className="relative min-h-screen bg-muted p-4">{children}</div></EditorTheme>;
}

const header = {
  backHref: adminStoryHref(adminStoryPath({ page: "flows", tenantKey: demoTenant.key }), "dark"),
  flowName: "New Patient Appointment Intake",
  revision: 3,
  publishedRevision: 2,
  onEditFlowName: () => {},
  onSaveDraft: () => {},
  onPublish: () => {},
};
const meta = {
  title: "Vxpipe/Console/Flow Editor/components/Canvas controls",
  parameters: { layout: "fullscreen" },
} satisfies Meta;
export default meta;
type Story = StoryObj<typeof meta>;

const headerIssues = [
  { code: "invalid_flow", path: ["name"], reason: "Enter a name." },
  { code: "invalid_flow", path: [], reason: "Incomplete draft." },
];

function HeaderExample({ theme, saving = false }: { theme: "light" | "dark"; saving?: boolean }) {
  const { source } = reviewDocument("editor");
  const dialer = useDialerFixture("editor", source);
  const review = useReviewFixture("editor");
  return <EditorTheme theme={theme}>
    <FlowDialer {...dialer(source)} flowName={header.flowName} theme={theme}
      draft={{ editVersion: 1, dirty: true, readOnly: false, busy: saving, save: header.onSaveDraft,
        resolveBeforeStart: "Resolve the errors in Review before starting a call." }}
      renderEditor={(actions, reviewActions) => <FlowReview {...review(source, headerIssues)}
        flowName={header.flowName} revision="Unsaved changes" onShow={() => {}} actions={actions} reviewActions={reviewActions}
        renderEditor={headerActions => <div className="min-h-full bg-muted p-4">
          <FlowEditorHeader {...header} layout="settings" dirty saving={saving} allIssues={headerIssues} headerActions={headerActions} />
        </div>} />} />
  </EditorTheme>;
}

export const Header: StoryObj<typeof HeaderExample> = {
  args: { theme: "light" },
  argTypes: { theme: { options: ["light", "dark"], control: "select" } },
  render: args => <HeaderExample {...args} />,
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByRole("button", { name: "Edit flow name" })).toBeEnabled();
    await expect(canvas.getByRole("button", { name: "Review" })).toBeVisible();
    await expect(canvas.getByRole("button", { name: "Dialer" })).toBeVisible();
    await expect(canvas.getByRole("button", { name: "More actions" })).toBeEnabled();
    await expect(canvas.getByText("v2 · Unpublished changes")).toBeVisible();
  },
};
export const HeaderSaving: StoryObj<typeof HeaderExample> = {
  ...Header,
  args: { theme: "light", saving: true },
  play: async ({ canvasElement }) => {
    await expect(within(canvasElement).getByRole("button", { name: "Saving…" })).toBeDisabled();
  },
};
function NameDialogStory() {
  const [value, setValue] = useState("New Patient Appointment Intake");
  const [open, setOpen] = useState(true);
  return <StoryProviders><FlowNameDialog open={open} value={value} onValueChange={setValue}
    onCancel={() => setOpen(false)} onSubmit={(event) => { event.preventDefault(); setOpen(false); }} /></StoryProviders>;
}
export const NameDialog: Story = {
  render: () => <NameDialogStory />,
  play: async ({ canvasElement }) => {
    const body = within(canvasElement.ownerDocument.body);
    const dialog = await body.findByRole("dialog", { name: "Edit flow name" });
    const input = within(dialog).getByRole("textbox", { name: "Flow name" });
    await userEvent.clear(input);
    await userEvent.type(input, "Reception");
    await expect(input).toHaveValue("Reception");
  },
};
export const Toolbar: Story = {
  render: () => <StoryProviders><FlowEditorToolbar onAddNode={() => {}} onArrangeNodes={() => {}} onOpenCallSettings={() => {}} /></StoryProviders>,
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByRole("toolbar", { name: "Flow tools" })).toBeVisible();
    await expect(canvas.getByRole("button", { name: "Add agent" })).toBeEnabled();
  },
};

const storyNodeTypes = { flowNode: FlowNode };
export const NodeCards: Story = {
  render: () => <StoryProviders><div className="grid grid-cols-1 gap-4 rounded-md border border-border bg-background p-5 xl:grid-cols-3">
    {canvasGraph(editorFixture, "intake", { intake: 2 }).nodes.map((node) => <div key={node.id} className="relative flex h-56 min-w-0 items-center justify-center rounded-md border border-border bg-muted"><ReactFlow defaultNodes={[{ ...node, position: { x: 0, y: 0 } }]} nodeTypes={storyNodeTypes} nodesDraggable={false} nodesConnectable={false} fitView fitViewOptions={{ padding: 0.15, maxZoom: 1 }} /></div>)}
  </div></StoryProviders>,
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    for (const label of ["Entry", "intake", "specialist", "2 tools"]) {
      await waitFor(() => expect(canvas.getByText(label, { exact: true })).toBeVisible());
    }
  },
};

export const CanvasShell: Story = {
  decorators: editor.decorators,
  render: () => <editor.component {...editor.args} scenario="unpublished" />,
};

const invalid = pageSnapshot("invalid").document;
agent(invalid.source, "intake").first_message = { mode: "fixed_text", text: "" };

export const CanvasIssues: Story = {
  decorators: editor.decorators,
  render: () => <editor.component {...editor.args} scenario="unpublished" initialDocument={invalid} />,
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByRole("button", { name: "Call settings" })).toHaveAttribute("aria-description", "1 issue");
    await expect(canvas.getByRole("button", { name: "3 issues" })).toBeVisible();
  },
};

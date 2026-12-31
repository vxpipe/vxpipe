import { storyPhoneNumbers, storyTelnyx, storyTwilio, storyTwilioNumbers } from "./phone-number-fixtures";
import { toolCatalogFixture } from "./toolCatalogFixture";
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { editorFixture } from "./editorFixtures";
import { FlowEditor } from "./flow-editor";
import type { FlowCanvasProps } from "./flow-canvas";
import { projectGraph } from "./graph";
import type { EditorResult, EditorSnapshot } from "./editor-state";
import type { ExecuteEditorRequest } from "./use-editor";

vi.mock("./flow-canvas", () => ({ FlowCanvas: (props: FlowCanvasProps) => <div>
  {projectGraph(props.document).nodes.map((node) => <button key={node.id} onClick={() => props.onSelectNode(node.id)}>Select {node.id}</button>)}
  {projectGraph(props.document).edges.map((edge) => <button key={edge.id} onClick={() => props.onSelectEdge(edge.id)}>Select {edge.id}</button>)}
  <button onClick={() => props.onConnect("intake", "agent")}>Connect intake to agent</button>
</div> }));
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });
const snapshot: EditorSnapshot = { document: structuredClone(editorFixture), saved: { flowId: "appointments", revision: 3, publishedRevision: null } };
snapshot.document.source.defaults = {
  model_type: "llm",
  capabilities: {
    llm: { provider: "google", model: "gemini-2.5-flash" },
    text_to_speech: { provider: "morse_code", model: "morse" },
    speech_to_text: { provider: "morse_code", model: "morse" },
  },
};
const properties = () => ({ snapshot, catalog: modelCatalogFixture, lookups: { telephonyServices: [], credentialNames: {}, mcpIntegrations: [], toolCatalog: { ...toolCatalogFixture, tools: [...toolCatalogFixture.tools, { type: "host" as const, tool: "availability", description: "Test availability action." }, { type: "host" as const, tool: "lookup", description: "Test lookup action." }] } },
  backHref: "/flows", servicesHref: "/services", onNavigate: vi.fn(), onReload: vi.fn(async () => snapshot),
  execute: vi.fn<ExecuteEditorRequest>(async () => ({ status: 201, revision: 4 })) });
const click = (name: string) => fireEvent.click(screen.getByRole("button", { name }));
const saveDraft = () => {
  fireEvent.keyDown(screen.getByRole("button", { name: "More actions" }), { key: "ArrowDown" });
  fireEvent.click(screen.getByRole("menuitem", { name: "Save as draft" }));
};
const openJsonEditor = () => {
  fireEvent.keyDown(screen.getByRole("button", { name: "More actions" }), { key: "ArrowDown" });
  fireEvent.click(screen.getByRole("menuitem", { name: "JSON editor" }));
};
const expectDraftDisabled = () => {
  fireEvent.keyDown(screen.getByRole("button", { name: "More actions" }), { key: "ArrowDown" });
  expect(screen.getByRole("menuitem", { name: "Save as draft" })).toHaveAttribute("aria-disabled", "true");
  fireEvent.keyDown(screen.getByRole("menu"), { key: "Escape" });
};
const fill = (name: string, value: string) => fireEvent.change(screen.getByRole("textbox", { name }), { target: { value } });
const rename = (value: string) => {
  click("Edit flow name");
  fireEvent.change(within(screen.getByRole("dialog", { name: "Edit flow name" })).getByRole("textbox", { name: "Flow name" }), { target: { value } });
  click("Save name");
};

test("new agents require a user-written prompt before saving", async () => {
  const props = properties();
  render(<FlowEditor {...props} />);
  click("Add agent");
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveValue("Agent");
  expect(screen.getByRole("textbox", { name: "Prompt" })).toHaveValue("");
  saveDraft();
  expect(props.execute).not.toHaveBeenCalled();
  expect(screen.getByRole("textbox", { name: "Prompt" })).toHaveAttribute("aria-invalid", "true");
  fill("Prompt", "   "); saveDraft();
  expect(props.execute).not.toHaveBeenCalled();
  fill("Prompt", "Help customers change their appointment. Ask for the current booking, confirm their preferred new time, and explain the next steps."); saveDraft();
  await waitFor(() => expect(props.execute).toHaveBeenCalledOnce());
  const request = props.execute.mock.calls[0]?.[0];
  if (request?.action !== "save") throw new Error("Expected a saved draft");
  expect(request.source.participants.p1).toMatchObject({ type: "agent", name: "Agent", prompt: "Help customers change their appointment. Ask for the current booking, confirm their preferred new time, and explain the next steps." });
});

test("source edits save exactly, update revision badges and publish the saved revision", async () => {
  const props = properties(); render(<FlowEditor {...props} />);
  rename("Renamed call");
  expect(screen.getByRole("button", { name: "Edit flow name" })).toHaveTextContent("Renamed call");
  expect(screen.getByRole("button", { name: "Publish" })).toBeEnabled();
  saveDraft();
  expect(await screen.findByText("Draft saved")).toBeVisible();
  expect(props.execute).toHaveBeenCalledWith(expect.objectContaining({ action: "save", source: { ...snapshot.document.source, name: "Renamed call" } }), expect.any(AbortSignal));
  props.execute.mockResolvedValue({ status: 200, revision: 4 });
  click("Publish");
  expect(await screen.findByText("Published")).toBeVisible();
  expect(screen.getByText("v4 Published")).toBeVisible();
  expect(screen.queryByText("Unsaved changes")).not.toBeInTheDocument();
});

test("name issues open the header rename dialog with the error and can be corrected", async () => {
  const props = properties();
  props.execute.mockResolvedValueOnce({ status: 422, error: { code: "invalid_flow", path: ["name"], reason: "Choose a different name" } });
  render(<FlowEditor {...props} />); saveDraft();
  await screen.findByText("Couldn't save: Flow name Choose a different name"); click("Show");
  const name = within(screen.getByRole("dialog", { name: "Edit flow name" })).getByRole("textbox", { name: "Flow name" });
  await waitFor(() => expect(name).toHaveFocus());
  expect(name).toHaveAccessibleDescription("Choose a different name");
  fireEvent.change(name, { target: { value: "Updated name" } }); click("Save name");
  expect(screen.getByRole("button", { name: "Edit flow name" })).toHaveTextContent("Updated name");
  expect(screen.queryByText("Choose a different name")).not.toBeInTheDocument();
});

test("blocked save shows the first issue, selects its inspector and focuses the field", async () => {
  const props = properties(); render(<FlowEditor {...props} />);
  click("Select intake"); fill("Prompt", ""); click("Call settings"); saveDraft();
  expect(props.execute).not.toHaveBeenCalled();
  expect(screen.getByText("Fix 1 issue before saving")).toBeVisible();
  click("Show first issue");
  await waitFor(() => expect(screen.getByRole("textbox", { name: "Prompt" })).toHaveFocus());
  click("1 issue");
  expect(screen.getByRole("region", { name: "Flow review" })).toBeVisible();
});

test("backend field errors survive unrelated edits and disappear when their field changes", async () => {
  const props = properties();
  props.execute.mockResolvedValue({ status: 422, error: { code: "invalid_flow", path: ["participants", "intake", "prompt"], reason: "needs a greeting" } });
  render(<FlowEditor {...props} />); saveDraft();
  await screen.findByText("Couldn't save: Agent intake › Prompt needs a greeting"); click("Show");
  expect(screen.getByRole("textbox", { name: "Prompt" })).toHaveAttribute("aria-invalid", "true");
  rename("Renamed draft");
  expect(screen.getByText("needs a greeting")).toBeVisible();
  fill("Prompt", "Hello. How can I help? Listen carefully to the caller, ask one question at a time, and confirm the details before taking action.");
  expect(screen.queryByText("needs a greeting")).not.toBeInTheDocument();
  expect(screen.queryByRole("button", { name: "1 issue" })).not.toBeInTheDocument();
});

test("retry uses current source and replaces the previous notification", async () => {
  const props = properties(); props.execute.mockRejectedValueOnce(new Error("offline"));
  render(<FlowEditor {...props} />); saveDraft();
  await screen.findByText("Couldn't save. Try again"); rename("Retry draft"); click("Retry");
  await screen.findByText("Draft saved");
  expect(props.execute).toHaveBeenLastCalledWith(expect.objectContaining({ source: expect.objectContaining({ name: "Retry draft" }) }), expect.any(AbortSignal));
  expect(screen.getAllByLabelText("Notification")).toHaveLength(1);
});

test("back navigation retains edits until the operator confirms leaving", () => {
  const props = properties(); render(<FlowEditor {...props} />); rename("Keep me");
  fireEvent.click(screen.getByRole("link", { name: "Back to flows" }));
  expect(props.onNavigate).not.toHaveBeenCalled();
  click("Keep editing"); expect(screen.getByRole("button", { name: "Edit flow name" })).toHaveTextContent("Keep me");
  fireEvent.click(screen.getByRole("link", { name: "Back to flows" })); click("Leave page");
  expect(props.onNavigate).toHaveBeenCalledWith("/flows");
});

test("conflict reload asks before discarding changes and replaces them only after success", async () => {
  const props = properties();
  props.execute.mockResolvedValue({ status: 409, error: { code: "revision_conflict" } });
  props.onReload.mockResolvedValue({ ...snapshot, saved: { ...snapshot.saved!, revision: 8 } });
  render(<FlowEditor {...props} />); rename("Unsaved draft"); saveDraft();
  const previousCard = screen.getByText("Select intake");
  await screen.findByText("This flow changed while saving. Reload to see the latest revision"); click("Reload");
  expect(props.onReload).not.toHaveBeenCalled();
  fireEvent.click(within(screen.getByRole("alertdialog")).getByRole("button", { name: "Reload latest revision" }));
  await waitFor(() => expect(screen.getByRole("button", { name: "Edit flow name" })).toHaveTextContent(snapshot.document.source.name!));
  expect(screen.getByText("Select intake")).not.toBe(previousCard);
});

test.each([{ width: 1440, readOnly: false }, { width: 390, readOnly: false }, { width: 1440, readOnly: true }])("a transfer edge opens its source's Transfers tab at $width px with readOnly=$readOnly", ({ width, readOnly }) => {
  vi.stubGlobal("innerWidth", width);
  const props = properties();
  render(<FlowEditor {...props} snapshot={{ ...snapshot, document: { ...snapshot.document, readOnly } }} />);
  if (width >= 1024) click("Select specialist");
  click("Select transfer:intake:specialist");
  const sidebar = within(screen.getByRole(width < 1024 ? "dialog" : "region", { name: "Agent settings for intake" }));
  expect(sidebar.getByRole("textbox", { name: "Agent name" })).toHaveValue("intake");
  expect(sidebar.getByRole("textbox", { name: "Agent name" })).toHaveAttribute("placeholder", "intake");
  expect(sidebar.getByRole("tab", { name: "Transfers" })).toHaveAttribute("data-state", "active");
  expect(sidebar.getByRole("button", { name: "Remove transfer to specialist" })).toHaveProperty("disabled", readOnly);
  expect(sidebar.queryByText("Source", { exact: true })).not.toBeInTheDocument();
  expect(sidebar.queryByText("Target", { exact: true })).not.toBeInTheDocument();
  expect(sidebar.queryByRole("button", { name: "Delete transfer" })).not.toBeInTheDocument();
  expect(screen.queryByText("Unsaved changes")).not.toBeInTheDocument();
  expect(props.execute).not.toHaveBeenCalled();
});

test("after following an edge, tabs stay navigable and clicking the edge returns to Transfers", () => {
  render(<FlowEditor {...properties()} />);
  click("Select transfer:intake:specialist");
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Prompt" }), { button: 0 });
  expect(screen.getByRole("textbox", { name: "Prompt" })).toBeVisible();
  click("Select transfer:intake:specialist");
  expect(screen.getByRole("tab", { name: "Transfers" })).toHaveAttribute("data-state", "active");
});

test.each(["Select $entry-edge", "Select $entry", "Call settings"])("%s opens the call-wide Connection settings", (selection) => {
  render(<FlowEditor {...properties()} />);
  click("Select intake");
  click(selection);
  expect(screen.getByRole("region", { name: "Call settings" })).toBeVisible();
  expect(screen.getByRole("tab", { name: "Connection" })).toHaveAttribute("data-state", "active");
  expect(screen.queryByRole("button", { name: "Delete agent" })).not.toBeInTheDocument();
});

test("Show opens the whole-call JSON for an entry-specific override without a form control", async () => {
  const props = properties();
  props.execute.mockResolvedValue({ status: 422, error: { code: "invalid_flow", path: ["participants", "caller", "while_present"], reason: "Review the entry override" } });
  render(<FlowEditor {...props} />); saveDraft();
  await screen.findByText("Couldn't save: Flow JSON › Caller Review the entry override"); click("Show");
  expect(screen.getByRole("textbox", { name: "Flow JSON" })).toBeVisible();
});

test("add, connect, rename and remove a transfer keep the portable source in sync", () => {
  render(<FlowEditor {...properties()} />); click("Add agent");
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveValue("Agent");
  click("Select intake");
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Transfers" }), { button: 0 });
  click("Add destination"); click("Add Agent");
  expect(screen.getByRole("button", { name: "Remove transfer to Agent" })).toBeVisible();
  click("Select p1"); fill("Agent name", "helper"); fireEvent.blur(screen.getByRole("textbox", { name: "Agent name" }));
  click("Select transfer:intake:p1"); click("Remove transfer to helper"); openJsonEditor();
  const source = JSON.parse((screen.getByRole("textbox", { name: "Flow JSON" }) as HTMLTextAreaElement).value);
  expect(source.participants.p1).toMatchObject({ type: "agent", name: "helper" });
  expect(source.participants.intake.transfers).toEqual(["specialist"]);
  expect(source).not.toHaveProperty("nodes"); expect(source).not.toHaveProperty("edges");
});

test("duplicate name keeps the field draft and surfaces validation without an action failure", () => {
  render(<FlowEditor {...properties()} />); click("Select intake"); fill("Agent name", "specialist");
  fireEvent.blur(screen.getByRole("textbox", { name: "Agent name" }));
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveValue("specialist");
  expect(screen.getByText("must be unique within the flow")).toBeVisible();
  expect(screen.queryByText(/Couldn't rename/)).not.toBeInTheDocument();
});

test("whitespace-only and NFC-equivalent edits reconcile without dirtying the source", () => {
  render(<FlowEditor {...properties()} />); click("Select intake");
  const field = screen.getByRole("textbox", { name: "Agent name" });
  expect(field).toHaveValue("intake");
  fireEvent.change(field, { target: { value: "  intake  " } });
  fireEvent.blur(field);
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveValue("intake");
  expect(screen.queryByText("Unsaved changes")).not.toBeInTheDocument();
  expect(screen.queryByText(/must be unique|must be a trimmed/)).not.toBeInTheDocument();
});

test("Escape discards a name draft and Tab does not save it", () => {
  render(<FlowEditor {...properties()} />); click("Select intake");
  const field = screen.getByRole("textbox", { name: "Agent name" });
  fireEvent.change(field, { target: { value: "Discarded" } });
  fireEvent.keyDown(field, { key: "Escape" });
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveValue("intake");
  fireEvent.blur(field);
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveValue("intake");
  expect(screen.queryByText("Unsaved changes")).not.toBeInTheDocument();
});

test("Enter commits a name without moving focus to the document body", () => {
  render(<FlowEditor {...properties()} />); click("Select intake");
  const field = screen.getByRole("textbox", { name: "Agent name" });
  field.focus();
  fireEvent.change(field, { target: { value: "Helper" } });
  fireEvent.keyDown(field, { key: "Enter" });
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveValue("Helper");
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveFocus();
  expect(screen.getByText("Unsaved changes")).toBeVisible();
});

test("adding a participant on a phone opens its inspector", () => {
  vi.stubGlobal("innerWidth", 390);
  render(<FlowEditor {...properties()} />); click("Add agent");
  expect(screen.getByRole("dialog", { name: "Agent settings for Agent" })).toBeVisible();
  expect(screen.getByRole("textbox", { name: "Agent name" })).toHaveValue("Agent");
});

test("Open services uses the same unsaved-change guard", async () => {
  const props = properties(); props.execute.mockResolvedValue({ status: 422, error: { code: "provider_credential_unavailable", path: ["defaults", "capabilities", "llm"] } });
  render(<FlowEditor {...props} />); rename("Keep draft"); saveDraft();
  await screen.findAllByText("No usable google credential for this tenant"); click("Open services");
  expect(props.onNavigate).not.toHaveBeenCalled(); click("Leave page");
  expect(props.onNavigate).toHaveBeenCalledWith("/services");
});

test("a failed reload keeps the current draft and offers another reload", async () => {
  const props = properties(); props.execute.mockResolvedValue({ status: 409, error: { code: "revision_conflict" } });
  props.onReload.mockRejectedValue(new Error("offline"));
  render(<FlowEditor {...props} />); rename("Keep draft"); saveDraft();
  const previousCard = screen.getByText("Select intake");
  await screen.findByText("This flow changed while saving. Reload to see the latest revision"); click("Reload"); click("Reload latest revision");
  await screen.findByText("Couldn't reload. Your changes are still here.");
  expect(screen.getByText("Select intake")).toBe(previousCard);
  expect(screen.getByRole("button", { name: "Edit flow name" })).toHaveTextContent("Keep draft");
  expect(screen.getByText("Draft")).toBeVisible();
  expect(screen.getByRole("button", { name: "Reload" })).toBeEnabled();
});

test("the browser unload guard clears after saving and is absent for historical viewing", async () => {
  const props = properties(); const view = render(<FlowEditor {...props} />);
  rename("New name");
  const dirty = new Event("beforeunload", { cancelable: true }); window.dispatchEvent(dirty); expect(dirty.defaultPrevented).toBe(true);
  saveDraft(); await screen.findByText("Draft saved");
  // The saved status can render before the effect removes the unload listener.
  await waitFor(() => {
    const saved = new Event("beforeunload", { cancelable: true });
    window.dispatchEvent(saved);
    expect(saved.defaultPrevented).toBe(false);
  });
  view.unmount(); render(<FlowEditor {...properties()} snapshot={{ document: { ...snapshot.document, readOnly: true } }} />);
  const historical = new Event("beforeunload", { cancelable: true }); window.dispatchEvent(historical); expect(historical.defaultPrevented).toBe(false);
});

test("Show opens the phone inspector and focuses the requested field", async () => {
  vi.stubGlobal("innerWidth", 390);
  const initial = structuredClone(snapshot);
  if (initial.document.source.participants.intake?.type === "agent") initial.document.source.participants.intake.prompt = "";
  render(<FlowEditor {...properties()} snapshot={initial} />); saveDraft(); click("Show first issue");
  expect(screen.getByRole("dialog", { name: "Agent settings for intake" })).toBeVisible();
  await waitFor(() => expect(screen.getByRole("textbox", { name: "Prompt" })).toHaveFocus());
});

test("an unmapped backend error opens Review through Show and then the source", async () => {
  const props = properties(); props.execute.mockResolvedValue({ status: 422, error: { code: "invalid_flow", path: ["new_field"], reason: "unsupported field" } });
  render(<FlowEditor {...props} />); saveDraft(); await screen.findByText("Couldn't save: unsupported field"); click("Show");
  const review = screen.getByRole("region", { name: "Flow review" });
  expect(within(review).getByText("unsupported field")).toBeVisible();
  fireEvent.click(within(review).getByRole("button", { name: "Show source" }));
  expect(screen.getByRole("dialog", { name: "Flow source" })).toBeVisible();
});

test("the tool picker prevents adding an already enabled host tool", () => {
  render(<FlowEditor {...properties()} />); click("Select intake");
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Tools" }), { button: 0 }); click("Add tool");
  const dialog = screen.getByRole("dialog", { name: "Add tool" });
  expect(within(dialog).getByRole("button", { name: "availability" })).toBeDisabled();
  expect(within(dialog).getByText("Added")).toBeVisible();
  expect(within(dialog).queryByLabelText("Local tool key")).not.toBeInTheDocument();
});

test("an old recovery action cannot reload while a new save is pending", async () => {
  const props = properties();
  props.execute.mockResolvedValueOnce({ status: 409, error: { code: "revision_conflict" } });
  let finish!: (result: EditorResult) => void;
  props.execute.mockImplementationOnce(() => new Promise((resolve) => { finish = resolve; }));
  render(<FlowEditor {...props} />); saveDraft();
  await screen.findByText("This flow changed while saving. Reload to see the latest revision");
  saveDraft();
  expect(screen.getByRole("button", { name: "Reload" })).toBeDisabled();
  expect(props.onReload).not.toHaveBeenCalled();
  await act(async () => finish({ status: 201, revision: 4 }));
});


test("flow JSON applies to the draft and saves through the existing revision flow", async () => {
  const props = properties(); render(<FlowEditor {...props} />);
  openJsonEditor();
  const next = { ...snapshot.document.source, name: "Edited in JSON" };
  fill("Flow JSON", JSON.stringify(next));
  expect(screen.getByRole("button", { name: "Publish" })).toBeDisabled();
  click("Apply JSON");
  expect(screen.getByRole("heading", { name: "Edited in JSON" })).toBeInTheDocument();
  click("Close"); saveDraft();
  await waitFor(() => expect(props.execute).toHaveBeenCalledWith(expect.objectContaining({ source: next }), expect.any(AbortSignal)));
});

test("unapplied participant JSON survives switching participants and guards departure", () => {
  const props = properties(); render(<FlowEditor {...props} />);
  click("Select intake"); click("Agent JSON");
  fill("Agent JSON", '{');
  click("Select specialist"); click("Select intake");
  expect(screen.getByRole("textbox", { name: "Agent JSON" })).toHaveValue('{');
  expectDraftDisabled();
  fireEvent.click(screen.getByRole("link", { name: "Back to flows" }));
  expect(props.onNavigate).not.toHaveBeenCalled(); click("Keep editing");
  click("Discard JSON changes");
  expect(screen.getByRole("button", { name: "More actions" })).toBeEnabled();
});


test("Review JSON edits reopens a hidden participant draft", () => {
  render(<FlowEditor {...properties()} />); click("Select intake"); click("Agent JSON");
  fill("Agent JSON", '{'); click("Agent JSON");
  click("Review JSON edits");
  expect(screen.getByRole("textbox", { name: "Agent JSON" })).toHaveValue('{');
});

test.each(["removed", "made the call entry"])("a participant's JSON draft remains reviewable after it is %s", (change) => {
  render(<FlowEditor {...properties()} />); click("Select specialist"); click("Agent JSON");
  fill("Agent JSON", '{'); openJsonEditor();
  const next = structuredClone(snapshot.document.source);
  if (change === "removed") delete next.participants.specialist;
  else {
    next.incoming_call!.caller = "specialist";
    next.participants.specialist = next.participants.caller!;
    delete next.participants.caller;
  }
  if (next.participants.intake.type === "agent") delete next.participants.intake.transfers;
  fill("Flow JSON", JSON.stringify(next)); fireEvent.click(within(screen.getByRole("dialog", { name: "Flow source" })).getByRole("button", { name: "Apply JSON" })); click("Close");
  click("Review JSON edits");
  expect(screen.getByRole("textbox", { name: "Agent JSON" })).toHaveValue('{');
  click("Discard JSON changes");
  expect(screen.queryByRole("button", { name: "Review JSON edits" })).not.toBeInTheDocument();
});

test("retrying a failed save waits for unapplied JSON edits", async () => {
  const props = properties(); props.execute.mockRejectedValueOnce(new Error("offline"));
  render(<FlowEditor {...props} />); saveDraft();
  await screen.findByText("Couldn't save. Try again");
  click("Select intake"); click("Agent JSON"); fill("Agent JSON", '{');
  click("Agent JSON"); click("Retry");
  expect(props.execute).toHaveBeenCalledTimes(1);
  expect(screen.getByRole("textbox", { name: "Agent JSON" })).toHaveValue('{');
});

test("an invalid reply configuration error opens the participant Models tab, not tool visibility", async () => {
  const props = properties();
  const reason = "The agent reply configuration could not be validated. Review the highlighted settings.";
  props.execute.mockResolvedValue({ status: 422, error: { code: "unsupported_call_plan", path: ["participants", "intake", "capabilities", "llm", "model"], reason } });
  render(<FlowEditor {...props} />);
  rename("Changed before rejection");
  saveDraft();
  await screen.findByText(`Couldn't save: Agent intake › Language model ${reason}`);
  click("Show");
  expect(screen.getByRole("tab", { name: "Models" })).toHaveAttribute("aria-selected", "true");
  expect(screen.getByText(reason)).toBeVisible();
  expect(screen.queryByRole("combobox", { name: "Default tool visibility" })).not.toBeInTheDocument();
  expect(screen.getByRole("button", { name: "Edit flow name" })).toHaveTextContent("Changed before rejection");
});

test("a written Entry opening survives a switch to speech-to-speech and stays publishable with its voice", async () => {
  const props = properties();
  const document = structuredClone(snapshot.document);
  document.source.defaults!.capabilities!.text_to_speech = { provider: "deepgram", model: "flux", options: { voice: "hannah" } };
  document.source.participants.__entry__ = { type: "entry", opening: { type: "text", text: "Welcome back." } };
  render(<FlowEditor {...props} snapshot={{ ...snapshot, document }} />);
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Models" }), { button: 0 });
  fireEvent.keyDown(screen.getByRole("combobox", { name: "AI agent type" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: "Speech-to-Speech" }));
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Connection" }), { button: 0 });
  expect(screen.getByRole("textbox", { name: "Opening message" })).toHaveValue("Welcome back.");
  expect(screen.queryByRole("button", { name: "Call settings → Models" })).not.toBeInTheDocument();
  expect(screen.getByRole("button", { name: "Publish" })).not.toBeDisabled();
  saveDraft();
  await waitFor(() => expect(props.execute).toHaveBeenCalledTimes(1));
  expect(props.execute.mock.calls[0]![0]).toMatchObject({ action: "save", source: { participants: { __entry__: { opening: { text: "Welcome back." } } } } });
});

test("editing, saving, publishing and reopening an ordered conversation language list", async () => {
  const props = properties();
  const initial = structuredClone(snapshot);
  initial.document.source.conversation_languages = ["en-GB", "es-MX"];
  const editor = render(<FlowEditor {...props} snapshot={initial} />);
  const openModels = () => fireEvent.mouseDown(screen.getByRole("tab", { name: "Models" }), { button: 0 });
  openModels();
  fireEvent.click(screen.getByRole("combobox", { name: "Conversation languages" }));
  const search = screen.getByRole("combobox", {name: "Search languages"});
  fireEvent.change(search, {target: {value: "fr-CA"}});
  await screen.findByRole("option", {name: /Canadian French/});
  fireEvent.keyDown(search, {key: "Enter"});
  fireEvent.keyDown(search, {key: "Escape"});
  saveDraft();
  await screen.findByText("Draft saved");
  const request = props.execute.mock.calls[0]?.[0];
  if (request?.action !== "save") throw new Error("Expected a saved draft");
  expect(request.source.conversation_languages).toEqual(["en-GB", "es-MX", "fr-CA"]);
  props.execute.mockResolvedValue({ status: 200, revision: 4 });
  click("Publish");
  await screen.findByText("Published");
  editor.unmount();
  render(<FlowEditor {...props} snapshot={{
    document: { source: request.source, readOnly: true },
    saved: { flowId: "appointments", revision: 4, publishedRevision: 4 },
  }} />);
  openModels();
  expect(screen.getAllByRole("button", {name: /^Remove (British English|Mexican Spanish|Canadian French)/}).map(button => button.parentElement?.textContent?.[0])).toEqual(["1", "2", "3"]);
});

test("participant JSON can be drafted while a first guardrail save assigns row identities", async () => {
  const { setGuardrailQuestions } = await import("./guardrails");
  const { setCapability } = await import("./edits");
  const props = properties();
  const selected = setCapability(props.snapshot.document, null, "decisions", { provider: "openai", model: "gpt-6-luna" });
  const question = { question: "In scope?", required_answer: "yes" as const };
  const document = setGuardrailQuestions(selected, "intake", "before_turn", [question]);
  let finish!: (result: EditorResult) => void;
  props.execute.mockImplementation(() => new Promise(resolve => { finish = resolve; }));
  render(<FlowEditor {...props} snapshot={{ document }} />);
  saveDraft();
  click("Select intake"); click("Agent JSON");
  fill("Agent JSON", JSON.stringify({ ...document.source.participants.intake, description: "My pending edit" }));
  expect(screen.getByRole("button", { name: "Apply JSON" })).toBeDisabled();
  const saved = setGuardrailQuestions(document, "intake", "before_turn", [{ ...question, id: "q_saved" }]);
  await act(async () => finish({ status: 201, revision: 1, flowId: "new", savedSource: saved.source }));
  expect((screen.getByRole("textbox", { name: "Agent JSON" }) as HTMLTextAreaElement).value).toContain("My pending edit");
  expect(screen.getByRole("button", { name: "Apply JSON" })).toBeDisabled();
});

test("undoing in a freshly selected agent cannot import another agent's instructions", () => {
  const initial = structuredClone(snapshot);
  const participants = initial.document.source.participants;
  if (participants.intake?.type !== "agent") throw new Error("Expected an intake agent");
  const mention = { start: 0, end: 5, text: "@Desk", kind: "participant" as const, participant_ref: "specialist" };
  participants.intake.prompt = "@Desk first agent.";
  participants.intake.prompt_mentions = [mention];
  participants.billing = { ...participants.intake, prompt: "@Desk second agent." };
  render(<FlowEditor {...properties()} snapshot={initial} />);
  click("Select intake");
  click("Select billing");
  const field = screen.getByRole("textbox", { name: "Prompt" });
  expect(field).toHaveValue("@specialist second agent.");
  fireEvent.keyDown(field, { key: "z", ctrlKey: true });
  expect(field).toHaveValue("@specialist second agent.");
});

test.each([["intake", "specialist"], ["specialist", "intake"]])("Data actions for %s round-trip through participant JSON, save and reload", async (owner, target) => {
  const props = properties();
  const view = render(<FlowEditor {...props} />);
  click("Select " + owner);
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Data" }), { button: 0 });
  fireEvent.click(within(screen.getByRole("region", { name: "Keypad" })).getByRole("button", { name: "Add" }));
  fireEvent.click(screen.getByRole("radio", { name: "6" }));
  if (owner === "intake") fireEvent.click(screen.getByRole("radio", { name: "Transfer" }));
  fireEvent.click(within(screen.getByRole("dialog")).getByRole("combobox"));
  fireEvent.click(await screen.findByRole("option", { name: target }));
  const save = within(screen.getByRole("dialog")).getByRole("button", { name: "Save" });
  await waitFor(() => expect(save).toBeEnabled());
  fireEvent.click(save);
  await screen.findByRole("button", { name: "Edit Caller key 6" });
  click("Agent JSON");
  const participant = JSON.parse((screen.getByRole("textbox", { name: "Agent JSON" }) as HTMLTextAreaElement).value);
  expect(participant.keypad_actions).toEqual({ caller: { "6": { type: "transfer", participant: target } } });
  participant.keypad_actions.caller["#"] = participant.keypad_actions.caller["6"];
  delete participant.keypad_actions.caller["6"];
  fill("Agent JSON", JSON.stringify(participant));
  click("Apply JSON");
  saveDraft();
  await screen.findByText("Draft saved");
  const request = props.execute.mock.calls[0]?.[0];
  if (request?.action !== "save") throw new Error("Missing save request");
  view.unmount();
  render(<FlowEditor {...props} snapshot={{ ...snapshot, document: { ...snapshot.document, source: JSON.parse(JSON.stringify(request.source)) } }} />);
  openJsonEditor();
  expect(JSON.parse((screen.getByRole("textbox", { name: "Flow JSON" }) as HTMLTextAreaElement).value).participants[owner!]).toEqual(participant);
  click("Close");
  click("Select " + owner);
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Data" }), { button: 0 });
  expect(screen.getByRole("button", { name: "Edit Caller key #" })).toBeVisible();
});

function renderPhoneEditor({ twilio = false, telnyxEntry = false } = {}) {
  const props = properties();
  const id = "11111111-1234-4321-8000-000000000001";
  const service = "asterisk_" + id;
  const initial = structuredClone(props.snapshot);
  initial.document.source.participants.caller = {
    type: "human",
    connection: {
      mode: "receive", admission: "start_call",
      ...(telnyxEntry ? { service: "telnyx", number: "+15550001000" } :
        { service, connection_type: "sip" as const, sip_credential_id: id }),
    },
  };
  return render(<FlowEditor {...props} snapshot={initial} lookups={{
    ...props.lookups,
    asteriskAccounts: [{ name: "Library", extension: "2001", id, service }],
    telephonyServices: twilio ? [storyTelnyx, storyTwilio] : [storyTelnyx],
    phoneNumbers: (key, ...args) =>
      (key === storyTwilio.key ? storyTwilioNumbers : storyPhoneNumbers)(key, ...args),
  }} />);
}

test("search the incoming picker by extension", () => {
  renderPhoneEditor();
  fireEvent.keyDown(screen.getByRole("combobox", { name: "Incoming connection" }), { key: "Enter" });
  fireEvent.change(screen.getByPlaceholderText("Search connections…"), { target: { value: "2001" } });
  expect(screen.getAllByRole("option")).toHaveLength(1);
  expect(screen.getByRole("option", { name: /Library/ })).toBeVisible();
});

test("Telnyx opens Phone connection and only replaces the account after assignment", async () => {
  renderPhoneEditor();
  const picker = screen.getByRole("combobox", { name: "Incoming connection" });
  function openTelnyx() {
    fireEvent.keyDown(picker, { key: "Enter" });
    fireEvent.click(screen.getByRole("option", { name: /Telnyx/ }));
    return within(screen.getByRole("dialog", { name: "Telnyx phone connection" }));
  }
  fireEvent.click(openTelnyx().getByRole("button", { name: "Cancel" }));
  expect(picker).toHaveTextContent("Library");
  const modal = openTelnyx();
  expect(modal.queryByLabelText("Telephony service")).toBeNull();
  expect(modal.getByLabelText("Connection type")).toBeVisible();
  fireEvent.click(await modal.findByRole("radio", { name: /Appointments/ }));
  fireEvent.click(modal.getByRole("button", { name: "Assign number" }));
  expect(picker).toHaveTextContent("+15550003000");
  expect(await openTelnyx().findByRole("radio", { name: /Appointments/ })).toBeChecked();
});

test("disconnected Twilio remains searchable but cannot open a phone dialog", () => {
  renderPhoneEditor();
  fireEvent.click(screen.getByRole("combobox", { name: "Incoming connection" }));
  fireEvent.change(screen.getByPlaceholderText("Search connections…"), { target: { value: "twilio" } });
  const option = screen.getByRole("option", { name: /Twilio.*Not connected/ });
  expect(option).toHaveAttribute("aria-disabled", "true");
  fireEvent.click(option);
  expect(screen.queryByRole("dialog", { name: /phone connection/i })).toBeNull();
});

test("connected Twilio opens number selection without a second provider choice", async () => {
  renderPhoneEditor({ twilio: true });
  const picker = screen.getByRole("combobox", { name: "Incoming connection" });
  fireEvent.click(picker);
  fireEvent.click(screen.getByRole("option", { name: /Twilio/ }));
  const modal = within(screen.getByRole("dialog", { name: "Twilio phone connection" }));
  expect(modal.queryByRole("combobox", { name: "Call from" })).toBeNull();
  expect(modal.queryByLabelText("Telephony service")).toBeNull();
  expect(modal.queryByLabelText("Connection type")).toBeNull();
  fireEvent.click(await modal.findByRole("radio", { name: /Circulation/ }));
  fireEvent.click(modal.getByRole("button", { name: "Assign number" }));
  expect(picker).toHaveTextContent("Twilio");
  expect(picker).toHaveTextContent("+12025550144");
  fireEvent.click(picker);
  fireEvent.click(screen.getByRole("option", { name: /Telnyx/ }));
  expect(await screen.findByRole("radio", { name: /Appointments/ })).not.toBeChecked();
  expect(screen.getByRole("button", { name: "Assign number" })).toBeDisabled();
});

test("Add human uses the searchable picker and defaults caller ID to the same service's incoming number", async () => {
  renderPhoneEditor();
  fireEvent.click(screen.getByRole("combobox", { name: "Incoming connection" }));
  fireEvent.click(screen.getByRole("option", { name: /Telnyx/ }));
  fireEvent.click(await screen.findByRole("radio", { name: /Appointments/ }));
  fireEvent.click(screen.getByRole("button", { name: "Assign number" }));
  fireEvent.click(screen.getByRole("button", { name: "Add human" }));
  fireEvent.click(await screen.findByRole("combobox", { name: "Transfer connection" }));
  expect(screen.getByRole("option", { name: /Twilio/ })).toHaveAttribute("aria-disabled", "true");
  fireEvent.click(screen.getByRole("option", { name: /Telnyx/ }));
  const modal = within(screen.getByRole("dialog", { name: "Telnyx phone connection" }));
  expect(modal.queryByLabelText("Telephony service")).toBeNull();
  expect(modal.getByLabelText("Call from")).toHaveTextContent("+15550003000");
  fireEvent.click(modal.getByRole("button", { name: "Use service" }));
  expect(screen.queryByLabelText("Call from")).toBeNull();
  expect(screen.getByRole("combobox", { name: "Transfer connection" })).toHaveTextContent("Caller ID");
  expect(screen.getByRole("combobox", { name: "Transfer connection" })).toHaveTextContent("+15550003000");
  expect(screen.getByRole("textbox", { name: /Phone number/ })).toHaveValue("");
});

test("a transfer on another provider needs a caller ID from its inventory", async () => {
  renderPhoneEditor({ twilio: true });
  fireEvent.click(screen.getByRole("button", { name: "Add human" }));
  fireEvent.click(await screen.findByRole("combobox", { name: "Transfer connection" }));
  fireEvent.click(screen.getByRole("option", { name: /Twilio/ }));
  const modal = within(screen.getByRole("dialog", { name: "Twilio phone connection" }));
  expect(modal.queryByRole("combobox", { name: "Call from" })).toBeNull();
  expect(modal.getByRole("button", { name: "Use service" })).toBeDisabled();
  fireEvent.click(await modal.findByRole("radio", { name: /Circulation/ }));
  fireEvent.click(modal.getByRole("button", { name: "Use service" }));
  expect(screen.getByRole("combobox", { name: "Transfer connection" })).toHaveTextContent("+12025550144");
  expect(screen.getByRole("textbox", { name: /Phone number/ })).toHaveValue("");
});

test("choosing another caller ID in the modal preserves the human destination", async () => {
  renderPhoneEditor({ telnyxEntry: true });
  fireEvent.click(screen.getByRole("button", { name: "Add human" }));
  const picker = await screen.findByRole("combobox", { name: "Transfer connection" });
  function open() {
    fireEvent.click(picker);
    fireEvent.click(screen.getByRole("option", { name: /Telnyx/ }));
  }
  open();
  fireEvent.click(screen.getByRole("button", { name: "Use service" }));
  const destination = screen.getByRole("textbox", { name: /Phone number/ });
  fireEvent.change(destination, { target: { value: "+12025550183" } });
  fireEvent.blur(destination);
  open();
  fireEvent.keyDown(screen.getByLabelText("Call from"), { key: "Enter" });
  fireEvent.click(await screen.findByRole("option", { name: "Another number" }));
  fireEvent.click(await screen.findByRole("radio", { name: /Appointments/ }));
  fireEvent.click(screen.getByRole("button", { name: "Use service" }));
  expect(picker).toHaveTextContent("+15550003000");
  expect(screen.getByRole("textbox", { name: /Phone number/ })).toHaveValue("+12025550183");
});

test("SIP destination extension survives switching participant tabs", async () => {
  renderPhoneEditor();
  fireEvent.click(screen.getByRole("button", { name: "Add human" }));
  fireEvent.click(await screen.findByRole("combobox", { name: "Transfer connection" }));
  fireEvent.click(screen.getByRole("option", { name: /Asterisk.*Library/ }));
  fireEvent.change(screen.getByLabelText("Destination extension"), { target: { value: "0101" } });
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Data" }), { button: 0 });
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Connection" }), { button: 0 });
  expect(screen.getByLabelText("Destination extension")).toHaveValue("0101");
});

test.each(["save", "publish"])("Review keeps all safe reasons from a rejected %s on one path", async action => {
  const props = properties();
  const path = ["participants", "intake", "prompt"];
  const first = { code: "invalid_flow", reason: "Start with a greeting", path };
  const second = { ...first, reason: "Mention the opening hours" };
  props.execute.mockResolvedValue({ status: 422, error: { code: "flow_not_publishable",
    reason: "Two instructions are incomplete", validationErrors: [first, second, first] } });
  render(<FlowEditor {...props} />);
  if (action === "save") saveDraft(); else click("Publish");
  fireEvent.click(await screen.findByRole("button", { name: "2 issues" }));
  const review = within(screen.getByRole("region", { name: "Flow review" }));
  expect(review.getByRole("tab", { name: "Errors 2" })).toHaveAttribute("aria-selected", "true");
  expect(review.getByText(first.reason)).toBeVisible();
  expect(review.getByText(second.reason)).toBeVisible();
  expect(review.queryByText("Two instructions are incomplete")).toBeNull();
  expect(screen.queryByRole("dialog")).toBeNull();
  fireEvent.click(review.getAllByRole("button", { name: /Show .*Prompt/ })[1]!);
  await waitFor(() => expect(screen.getByRole("textbox", { name: "Prompt" })).toHaveFocus());
});

test("action recovery is usable even when Review opens before a save finishes", async () => {
  let resolve!: (value: EditorResult) => void;
  const pending = new Promise<EditorResult>(done => { resolve = done; });
  const props = properties();
  props.execute.mockReturnValue(pending);
  render(<FlowEditor {...props} />);
  saveDraft();
  click("Review");
  await act(async () => resolve({ status: 503 }));
  expect(screen.getByRole("button", { name: "Retry" })).toBeVisible();
  expect(screen.getByRole("region", { name: "Flow review" })).toBeVisible();
});

test("every draft has Review and the real model inventory never shows Storybook rates", () => {
  render(<FlowEditor {...properties()} />);
  click("Review");
  expect(screen.getByRole("tab", { name: "All 0" })).toHaveAttribute("aria-selected", "true");
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Cost Preview" }), { button: 0 });
  expect(screen.getByRole("row", { name: /Gemini 2.5 Flash/ })).toHaveTextContent("Unknown");
  expect(screen.getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
  expect(screen.queryByText("Estimated AI cost")).toBeNull();
  expect(screen.queryByText(/Sample USD|\$.*\/min/)).toBeNull();
});

test("saved recording advice opens Warnings without disabling Save or Publish", () => {
  const initial = structuredClone(snapshot);
  initial.document.source.media_policy = { record_audio: true };
  initial.validationWarnings = [{ code: "recording_unavailable", reason: "Recording is disabled on this installation." }];
  render(<FlowEditor {...properties()} snapshot={initial} />);
  expect(screen.getByRole("button", { name: "Publish" })).toBeEnabled();
  fireEvent.keyDown(screen.getByRole("button", { name: "More actions" }), { key: "ArrowDown" });
  expect(screen.getByRole("menuitem", { name: "Save as draft" })).not.toHaveAttribute("aria-disabled", "true");
  fireEvent.keyDown(screen.getByRole("menu"), { key: "Escape" });
  click("1 warning");
  expect(screen.getByText("Warnings are for information only. They won’t prevent you from saving or publishing this flow.")).toBeVisible();
  expect(screen.getByRole("tab", { name: "Warnings 1" })).toHaveAttribute("aria-selected", "true");
  expect(screen.getByText("Recording is disabled on this installation.")).toBeVisible();
  click("Show recording settings");
  expect(screen.getByRole("tab", { name: /Media/ })).toHaveAttribute("aria-selected", "true");
});

test.each(["phone_entry_loop", "caller_id_not_in_inventory", "future_validation"])("a saved %s can be rechecked and holds Dialer until resolved", code => {
  const initial = { ...snapshot, validationErrors: [{ code, path: ["participants", "specialist", "connection", "number"], reason: "Recheck the connection" }] };
  render(<FlowEditor {...properties()} snapshot={initial} renderWorkspace={({ draft, renderEditor }) =>
    <>{renderEditor()}<output>{draft.resolveBeforeStart}</output></>} />);
  expect(screen.getByRole("button", { name: "Publish" })).toBeEnabled();
  expect(screen.getByText(/Review.*before starting a call/)).toBeVisible();
  click("1 issue");
  expect(screen.getByRole("tab", { name: "Errors 1" })).toBeVisible();
  if (code === "future_validation") expect(screen.getByRole("button", { name: "Show source" })).toBeVisible();
  else expect(screen.getByRole("button", { name: "Save to recheck" })).toBeEnabled();
});

test("a service failure has guarded recovery from Review", async () => {
  const props = properties();
  const initial = { ...snapshot, validationErrors: [{ code: "provider_credential_unavailable", path: ["defaults", "capabilities", "llm"] }] };
  render(<FlowEditor {...props} snapshot={initial} />);
  rename("Changed");
  click("1 issue");
  click("Open services");
  expect(screen.getByRole("alertdialog")).toBeVisible();
  expect(props.onNavigate).not.toHaveBeenCalled();
});

test("Review respects explicit read-only permission on a current draft with a retryable finding", () => {
  const props = properties();
  const initial = { ...snapshot, validationErrors: [{ code: "phone_entry_loop", path: ["participants", "specialist", "connection", "number"] }] };
  render(<FlowEditor {...props} lookups={{ ...props.lookups, canEdit: false }} snapshot={initial} />);
  click("Review");
  const review = within(screen.getByRole("region", { name: "Flow review" }));
  expect(review.queryByRole("button", { name: "Save to recheck" })).toBeNull();
  expect(review.getAllByText("Read only").length).toBeGreaterThan(0);
});

test.each(["UTC midnight", "tab resume", "midnight after sleep", "a silent clock jump"])("Cost Preview updates on %s without editing the saved flow", event => {
  const before = new Date("2026-12-31T23:59:59Z");
  const startAtNoon = event === "midnight after sleep" || event === "a silent clock jump";
  vi.useFakeTimers({ now: startAtNoon ? new Date("2026-12-31T12:00:00Z") : before });
  try {
    const props = properties();
    const llm = {
      input_per_million_tokens: 20, output_per_million_tokens: 0,
      schedule: { period: { until: "2027-01-01" }, rates: { input_per_million_tokens: 10, output_per_million_tokens: 0 } },
    };
    const prices = { schema_version: 1, currency: "USD", providers: {
      google: { models: { "gemini-2.5-flash": { llm } } },
      morse_code: { models: { morse: {
        speech_to_text: { per_minute: 0.02 }, text_to_speech: { per_thousand_characters: 0.2 },
      } } },
    } };
    render(<FlowEditor {...props} lookups={{ ...props.lookups, prices }} />);
    click("Review");
    fireEvent.mouseDown(screen.getByRole("tab", { name: "Cost Preview" }), { button: 0 });
    expect(screen.getByText("Before Jan 1, 2027")).toBeVisible();
    if (event === "midnight after sleep") act(() => {
      vi.setSystemTime(before);
      document.dispatchEvent(new Event("visibilitychange"));
    });
    act(() => { vi.advanceTimersByTime(999); });
    expect(screen.getByText("$0.16/min")).toBeVisible();
    act(() => {
      if (event === "tab resume" || event === "a silent clock jump") {
        vi.setSystemTime(new Date("2027-01-02T10:00:00Z"));
        if (event === "tab resume") document.dispatchEvent(new Event("visibilitychange"));
        else vi.advanceTimersByTime(60_000);
      } else vi.advanceTimersByTime(1);
    });
    expect(screen.queryByText("Before Jan 1, 2027")).toBeNull();
    expect(screen.getByText("$0.20/min")).toBeVisible();
    expect(screen.getByText("$20.00 in · $0.00 out / 1M tokens")).toBeVisible();
    expect(props.execute).not.toHaveBeenCalled();
  } finally {
    vi.useRealTimers();
  }
});

test("the editor blocks saving duplicate agent keys until the JSON is corrected", async () => {
  const props = properties();
  render(<FlowEditor {...props} />);
  openJsonEditor();
  const source = { ...snapshot.document.source, name: "Repairs" };
  const clean = JSON.stringify(source);
  const duplicate = clean.replace('"intake":', '"intake":' + JSON.stringify(source.participants.intake) + ',"intake":');
  fill("Flow JSON", duplicate);
  click("Apply JSON");
  await screen.findByText(/Duplicate JSON key “intake”/);
  click("Close");
  expectDraftDisabled();
  expect(screen.getByRole("button", { name: "Publish" })).toBeDisabled();
  expect(props.execute).not.toHaveBeenCalled();
  click("Review JSON edits");
  expect(screen.getByRole("textbox", { name: "Flow JSON" })).toHaveValue(duplicate);
  fill("Flow JSON", clean);
  click("Apply JSON");
  await waitFor(() => expect(screen.queryByRole("button", { name: "Review JSON edits" })).toBeNull());
  click("Close");
  saveDraft();
  await waitFor(() => expect(props.execute).toHaveBeenCalledOnce());
  expect(props.execute.mock.calls[0]![0]).toMatchObject({ action: "save", source: { name: "Repairs" } });
});

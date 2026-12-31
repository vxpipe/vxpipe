import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import editor from "./flow_editor.stories";
import { dialerDocument } from "./dialerFixtures";
import { createCallDetailsStore } from "@vxpipe/core";
import { FlowDialer, type DialerProps } from "./FlowDialer";
import { parseCallInspectionResponse } from "../../callInspection";
import { observation } from "./dialer/testFixtures";

vi.mock("./flow-canvas", () => ({ FlowCanvas: () => null }));
afterEach(cleanup);
const button = (name: string) => screen.getByRole("button", { name });
const click = (name: string) => fireEvent.click(button(name));

test.each([["ready", "Start call"], ["ended", "Call again"]] as const)(
  "the %s dialer keeps edits and restores focus on Escape or Cancel", async (phase, action) => {
    const props = { ...liveProps(), flowName: "Reception", phase };
    const draft = { ...props.draft, dirty: true };
    render(<FlowDialer {...props} draft={draft} />);
    const trigger = button(action);
    for (const escape of [true, false]) {
      fireEvent.click(trigger);
      const prompt = screen.getByRole("alertdialog", { name: "Save draft before calling?" });
      expect(prompt).toHaveTextContent("This won’t publish the flow.");
      expect(button("Save draft & Proceed")).toBeEnabled();
      expect(button("Cancel")).toHaveFocus();
      if (escape) fireEvent.keyDown(button("Cancel"), { key: "Escape" });
      else click("Cancel");
      await waitFor(() => expect(trigger).toHaveFocus());
      expect(screen.queryByRole("alertdialog")).toBeNull();
      expect(draft.save).not.toHaveBeenCalled();
      expect(props.onStart).not.toHaveBeenCalled();
      expect(screen.getByText("Draft")).toBeVisible();
    }
  },
);

test.each(["saved", "failed", "focus moved"])("a confirmed call keeps keyboard focus through a delayed save (%s)", async result => {
  const props = { ...liveProps(), phase: "ready" as const };
  const draft = { ...props.draft, dirty: true, busy: true };
  const { rerender } = render(<FlowDialer {...props} draft={draft} />);
  click("Start call");
  click("Save draft & Proceed");
  expect(button("Saving draft…")).toBeDisabled();
  await waitFor(() => expect(screen.getByRole("complementary", { name: "Caller controls" })).toHaveFocus());
  if (result === "focus moved") button("Editor").focus();
  if (result === "failed") {
    rerender(<FlowDialer {...props} draft={{ ...draft, busy: false, error: "Save failed" }} />);
    expect(button("Start call")).toHaveFocus();
    expect(props.onStart).not.toHaveBeenCalled();
  } else {
    rerender(<FlowDialer {...props} draft={{ ...draft, busy: false, dirty: false,
      saved: { flowId: "reception", revision: 3, publishedRevision: null } }} />);
    expect(props.onStart).toHaveBeenCalledOnce();
    rerender(<FlowDialer {...props} phase="active" />);
    expect(button(result === "saved" ? "End call" : "Editor")).toHaveFocus();
  }
});

test("losing edit access closes an unanswered prompt without saving", () => {
  const props = { ...liveProps(), phase: "ready" as const };
  const draft = { ...props.draft, dirty: true };
  const { rerender } = render(<FlowDialer {...props} draft={draft} />);
  click("Start call");
  expect(button("Save draft & Proceed")).toBeEnabled();
  rerender(<FlowDialer {...props} draft={{ ...draft, readOnly: true }} />);
  expect(screen.queryByRole("alertdialog")).toBeNull();
  rerender(<FlowDialer {...props} draft={draft} />);
  expect(screen.queryByRole("alertdialog")).toBeNull();
  expect(draft.save).not.toHaveBeenCalled();
  expect(props.onStart).not.toHaveBeenCalled();
});

test.each(["saved", "failed"])("a clean draft waiting on an earlier write retains keyboard focus (%s)", async result => {
  const props = { ...liveProps(), phase: "ready" as const };
  const draft = { ...props.draft, saved: { flowId: "reception", revision: 1, publishedRevision: null } };
  const { rerender } = render(<FlowDialer {...props} draft={{ ...draft, busy: true }} />);
  button("Start call").focus();
  click("Start call");
  expect(screen.queryByRole("alertdialog")).toBeNull();
  expect(button("Saving draft…")).toBeDisabled();
  expect(screen.getByRole("complementary", { name: "Caller controls" })).toHaveFocus();
  rerender(<FlowDialer {...props} draft={{ ...draft, error: result === "failed" ? "Save failed" : undefined }} />);
  expect(button("Start call")).toHaveFocus();
  expect(draft.save).not.toHaveBeenCalled();
  expect(props.onStart).toHaveBeenCalledTimes(result === "saved" ? 1 : 0);
});

test("a clean unpublished draft starts without prompting or writing", () => {
  const props = { ...liveProps(), phase: "ready" as const };
  const draft = { ...props.draft, saved: { flowId: "reception", revision: 1, publishedRevision: null } };
  render(<FlowDialer {...props} draft={draft} />);
  click("Start call");
  expect(screen.queryByRole("alertdialog")).toBeNull();
  expect(draft.save).not.toHaveBeenCalled();
  expect(props.onStart).toHaveBeenCalledOnce();
});

test("a pending call cannot silently save edits exposed by an earlier write", () => {
  const props = { ...liveProps(), phase: "ready" as const };
  const draft = { ...props.draft, saved: { flowId: "reception", revision: 1, publishedRevision: null } };
  const { rerender } = render(<FlowDialer {...props} draft={{ ...draft, busy: true }} />);
  click("Start call");
  rerender(<FlowDialer {...props} draft={{ ...draft, dirty: true, saved: { ...draft.saved, revision: 2 } }} />);
  expect(draft.save).not.toHaveBeenCalled();
  expect(props.onStart).not.toHaveBeenCalled();
  expect(button("Save draft & Proceed")).toBeEnabled();
  click("Cancel");
  expect(button("Start call")).toBeEnabled();
});

test("losing edit access while a save is pending withdraws the call even if access returns", () => {
  const props = { ...liveProps(), phase: "ready" as const };
  const draft = { ...props.draft, dirty: true, busy: true };
  const { rerender } = render(<FlowDialer {...props} draft={draft} />);
  click("Start call");
  click("Save draft & Proceed");
  rerender(<FlowDialer {...props} draft={{ ...draft, readOnly: true }} />);
  rerender(<FlowDialer {...props} draft={{ ...draft, dirty: false, busy: false,
    saved: { flowId: "reception", revision: 1, publishedRevision: null } }} />);
  expect(props.onStart).not.toHaveBeenCalled();
  expect(button("Start call")).toBeEnabled();
});

test("a new edit withdraws a pending prompt and an already confirmed save", () => {
  const props = { ...liveProps(), phase: "ready" as const };
  const draft = { ...props.draft, dirty: true, busy: true };
  const { rerender } = render(<FlowDialer {...props} draft={draft} />);
  click("Start call");
  expect(button("Cancel")).toBeEnabled();
  rerender(<FlowDialer {...props} draft={{ ...draft, editVersion: 2 }} />);
  expect(screen.queryByRole("alertdialog")).toBeNull();
  click("Start call");
  click("Save draft & Proceed");
  expect(button("Saving draft…")).toBeDisabled();
  rerender(<FlowDialer {...props} draft={{ ...draft, editVersion: 3, busy: false, dirty: false }} />);
  expect(draft.save).not.toHaveBeenCalled();
  expect(props.onStart).not.toHaveBeenCalled();
});

test("an editor can inspect a test call without losing a draft or starting a call on entry", () => {
  render(<editor.component scenario="default" theme="light" dialer="editor" />);
  click("Edit flow name");
  fireEvent.change(screen.getByRole("textbox", { name: "Flow name" }), { target: { value: "Appointment changes" } });
  click("Save name");
  click("Dialer");
  expect(screen.getByText("No test calls yet")).toBeVisible();
  expect(button("Start call")).toBeEnabled();
  click("Editor");
  expect(button("Edit flow name")).toHaveTextContent("Appointment changes");
});

test("only a connected caller can send keys and each press has a matching event", async () => {
  render(<editor.component scenario="default" theme="light" dialer="ready" />);
  expect(button("Key 1")).toBeDisabled();
  click("Start call");
  expect(button("Key 1")).toBeDisabled();
  await screen.findByRole("button", { name: "End call" }, { timeout: 2500 });
  click("Mute microphone");
  click("Key 1");
  expect(await screen.findByText(/Keypad press 1 by Caller/)).toBeVisible();
  fireEvent.keyDown(button("Key 1"), { key: "1", repeat: true });
  fireEvent.keyDown(button("Key 1"), { key: "#", shiftKey: true });
  expect(screen.getAllByText(/Keypad press 1 by Caller/)).toHaveLength(1);
  expect(await screen.findByText(/Keypad press # by Caller/)).toBeVisible();
  click("Variables");
  expect(screen.getByText(/callback_requested/)).toBeVisible();
  click("Editor");
  expect(button("Unmute microphone")).toBeEnabled();
  click("Dialer");
  expect(screen.getByText(/callback_requested/)).toBeVisible();
  click("End call");
  expect(button("Key 1")).toBeDisabled();
  await screen.findByRole("button", { name: "Call again" });
  click("Conversation");
  expect(screen.getByText(/Keypad press # by Caller/)).toBeVisible();
});

test("a previous call stays distinct until the new session connects", async () => {
  render(<editor.component scenario="default" theme="light" dialer="previous" />);
  const details = screen.getByRole("region", { name: "Call details" });
  expect(within(details).getByText("Previous call")).toBeVisible();
  click("Start call");
  expect(within(details).getByText("Call ended")).toBeVisible();
  await screen.findByRole("button", { name: "End call" }, { timeout: 2500 });
  expect(within(details).queryByText("Previous call")).toBeNull();
  expect(within(details).queryByText(/Keypad press/)).toBeNull();
});

test("the ready fixture opens an eligible draft with accurate keypad guidance", () => {
  render(<editor.component scenario="default" theme="light" dialer="editor" />);
  expect(screen.queryByRole("button", { name: /issues/ })).toBeNull();
  expect(screen.queryByText(/Browser callers have no keypad/)).toBeNull();
});

test("the transfer follows its trigger and precedes the destination greeting", () => {
  render(<editor.component scenario="default" theme="light" dialer="ended" />);
  const result = screen.getByRole("region", { name: "Call details" }).textContent!;
  expect(result).toMatch(/Keypad press 6.*Transfer to Billing · completed.*through to billing.*Caller hung up/);
  click("Editor");
  click("Dialer");
  expect(screen.getByText("Previous call")).toBeVisible();
  expect(button("Start call")).toBeEnabled();
});

test("cancelling a new call restores the previous call without a new admission", () => {
  render(<editor.component scenario="default" theme="light" dialer="previous" />);
  click("Start call");
  click("Cancel");
  expect(screen.getByText("Previous call")).toBeVisible();
  expect(button("Start call")).toBeEnabled();
  expect(button("Key #")).toBeDisabled();
});

test("the test caller's number follows the incoming participant into inspection and variables", async () => {
  render(<editor.component scenario="default" theme="light" dialer="ready" />);
  const workspace = screen.getByRole("region", { name: "Flow dialer" });
  expect(workspace.querySelector("header")).toHaveTextContent("+1234567890");
  expect(workspace).not.toHaveTextContent("WebRTC test call");
  click("Start call");
  await screen.findByRole("button", { name: "End call" }, { timeout: 2500 });
  const details = screen.getByRole("region", { name: "Call details" });
  expect(details).toHaveTextContent("+1234567890");
  click("Variables");
  expect(details).toHaveTextContent("phone_number");
  expect(within(details).getAllByText(/\+1234567890/).length).toBeGreaterThan(1);
  click("End call");
  await screen.findByRole("button", { name: "Call again" });
  expect(details).toHaveTextContent("+1234567890");
  expect(workspace).not.toHaveTextContent("+15550001000");
});

test("a web caller has no simulated phone identity even if a different participant has a number", async () => {
  const document = dialerDocument();
  document.source.incoming_call!.caller = "visitor";
  document.source.participants.visitor = { type: "human", connection: { service: "web", mode: "receive", admission: "start_call" } };
  document.source.participants.caller = { type: "human", connection: { service: "telnyx", mode: "dial", admission: "transfer", number: "+15550001000" } };
  render(<editor.component scenario="default" theme="light" dialer="active" initialDocument={document} />);
  const workspace = screen.getByRole("region", { name: "Flow dialer" });
  expect(workspace.querySelector("header")).toHaveTextContent("WebRTC");
  expect(workspace).not.toHaveTextContent("WebRTC test call");
  click("Variables");
  expect(workspace).not.toHaveTextContent("+1234567890");
  expect(workspace).not.toHaveTextContent("+15550001000");
});

test("the pending call identifies its caller before a snapshot exists", () => {
  render(<editor.component scenario="default" theme="light" dialer="connecting" />);
  expect(screen.getByRole("region", { name: "Flow dialer" }).querySelector("header")).toHaveTextContent("+1234567890");
});

test("saving a new caller connection only changes the next test", async () => {
  render(<editor.component scenario="default" theme="light" dialer="active" />);
  const workspace = screen.getByRole("region", { name: "Flow dialer" });
  click("Editor");
  fireEvent.keyDown(screen.getByRole("combobox", { name: "Incoming connection" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: /WebRTC/ }));
  fireEvent.keyDown(button("More actions"), { key: "ArrowDown" });
  fireEvent.click(screen.getByRole("menuitem", { name: "Save as draft" }));
  await screen.findByLabelText("Notification");
  click("Dialer");
  expect(workspace.querySelector("header")).toHaveTextContent("+1234567890");
  click("End call");
  await screen.findByRole("button", { name: "Call again" });
  click("Editor");
  click("Dialer");
  expect(workspace.querySelector("header")).toHaveTextContent("WebRTC");
  expect(screen.getByRole("region", { name: "Call details" })).toHaveTextContent("+1234567890");
  click("Start call");
  await screen.findByRole("button", { name: "End call" }, { timeout: 2500 });
  click("Variables");
  expect(workspace).not.toHaveTextContent("+1234567890");
});

async function assignPhone() {
  fireEvent.keyDown(screen.getByRole("combobox", { name: "Incoming connection" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: /Telnyx/ }));
  fireEvent.click(await screen.findByRole("radio", { name: /Reception/ }));
  click("Assign number");
}

test.each([true, false])("WebRTC to Telnyx uses the draft caller, manual save %s", async manual => {
  render(<editor.component scenario="default" theme="light" dialer="editor" initialDocument={dialerDocument("web")} />);
  await assignPhone();
  if (manual) {
    fireEvent.keyDown(button("More actions"), { key: "ArrowDown" });
    fireEvent.click(screen.getByRole("menuitem", { name: "Save as draft" }));
    expect(await screen.findByLabelText("Notification")).toHaveTextContent("Draft saved");
  }
  click("Dialer");
  const workspace = screen.getByRole("region", { name: "Flow dialer" });
  expect(workspace.querySelector("header")).toHaveTextContent("+1234567890");
  expect(button("Start call")).toBeEnabled();
  click("Start call");
  if (manual) expect(screen.queryByText("Saving draft…")).toBeNull();
  else {
    click("Save draft & Proceed");
    expect(button("Saving draft…")).toBeDisabled();
    expect(button("Key 1")).toBeDisabled();
  }
  await screen.findByRole("button", { name: "End call" }, { timeout: 4000 });
  expect(workspace).not.toHaveTextContent("Saving draft");
  click("Variables");
  expect(screen.getByRole("region", { name: "Call details" })).toHaveTextContent("+1234567890");
  click("Editor");
  expect(screen.queryByText("Unsaved changes")).toBeNull();
});

test.each(["active", "previous", "ended"] as const)("hides the call ID in %s details", dialer => {
  render(<editor.component scenario="default" theme="light" dialer={dialer} />);
  const details = screen.getByRole("region", { name: "Call details" });
  expect(within(details).queryByRole("button", { name: "Copy call ID" })).toBeNull();
  expect(details).not.toHaveTextContent("000001");
});

test("a failed draft save preserves the previous result and edits, then retries once", async () => {
  render(<editor.component scenario="default" theme="light" dialer="previous" firstOutcome={{ status: 503 }} />);
  click("Editor");
  click("Edit flow name");
  fireEvent.change(screen.getByRole("textbox", { name: "Flow name" }), { target: { value: "New reception" } });
  click("Save name");
  click("Dialer");
  click("Start call");
  click("Save draft & Proceed");
  expect(button("Saving draft…")).toBeDisabled();
  const workspace = screen.getByRole("region", { name: "Flow dialer" });
  expect(await within(workspace).findByRole("alert", {}, { timeout: 2500 })).toHaveTextContent("Couldn't save. Try again");
  expect(button("Key 1")).toBeDisabled();
  expect(workspace).toHaveTextContent("Previous call");
  expect(workspace).toHaveTextContent("New reception");
  click("Start call");
  click("Save draft & Proceed");
  await screen.findByRole("button", { name: "End call" }, { timeout: 4000 });
  expect(within(workspace).queryByRole("alert")).toBeNull();
  expect(workspace).not.toHaveTextContent("Previous call");
});

test("returning to the editor while saving withdraws the call request", async () => {
  render(<editor.component scenario="new" theme="light" dialer="ready" />);
  click("Start call");
  click("Save draft & Proceed");
  expect(button("Saving draft…")).toBeDisabled();
  click("Editor");
  expect(await screen.findByLabelText("Notification", {}, { timeout: 3000 })).toHaveTextContent("Draft saved");
  click("Dialer");
  expect(button("Start call")).toBeEnabled();
  expect(screen.getByText("No test calls yet")).toBeVisible();
});

test("a first microphone request waits for the draft, then waits for access before connecting", async () => {
  const view = (microphone: "Waiting" | "Allow") =>
    <editor.component scenario="new" theme="light" dialer="ready" microphone={microphone} />;
  const { rerender } = render(view("Waiting"));
  expect(screen.queryByText("Waiting for microphone access")).toBeNull();
  click("Start call");
  click("Save draft & Proceed");
  expect(button("Saving draft…")).toBeDisabled();
  expect(await screen.findByText("Waiting for microphone access", {}, { timeout: 2500 })).toBeVisible();
  expect(screen.getByRole("region", { name: "Call details" })).toHaveTextContent("Allow microphone access in your browser");
  expect(screen.queryByText("Connecting…")).toBeNull();
  expect(button("Cancel")).toBeEnabled();
  expect(button("Key 1")).toBeDisabled();
  rerender(view("Allow"));
  expect(screen.getByText("Connecting…")).toBeVisible();
  expect(await screen.findByRole("button", { name: "End call" }, { timeout: 2500 })).toBeEnabled();
});

test("blocking the microphone keeps the previous call and allows an explicit retry", async () => {
  const view = (microphone: "Waiting" | "Block" | "Allow") =>
    <editor.component scenario="default" theme="light" dialer="previous" microphone={microphone} />;
  const { rerender } = render(view("Waiting"));
  click("Start call");
  expect(screen.getByText(/Allow microphone access in your browser/)).toBeVisible();
  expect(screen.getByText("Previous call")).toBeVisible();
  rerender(view("Block"));
  expect(screen.getByText(/Microphone blocked/)).toBeVisible();
  expect(button("Key 1")).toBeDisabled();
  rerender(view("Allow"));
  expect(screen.getByText("Previous call")).toBeVisible();
  click("Start call");
  expect(screen.queryByText(/Microphone blocked/)).toBeNull();
  expect(await screen.findByRole("button", { name: "End call" }, { timeout: 2500 })).toBeEnabled();
});

test.each(["Cancel", "Editor"])("%s withdraws the microphone request even if permission arrives later", action => {
  const view = (microphone: "Waiting" | "Allow") =>
    <editor.component scenario="default" theme="light" dialer="ready" microphone={microphone} />;
  const { rerender } = render(view("Waiting"));
  click("Start call");
  expect(screen.getByText("Waiting for microphone access")).toBeVisible();
  click(action);
  rerender(view("Allow"));
  if (action === "Editor") click("Dialer");
  expect(button("Start call")).toBeEnabled();
  expect(screen.getByText("No test calls yet")).toBeVisible();
});

test.each([
  ["denied", /edit access/i, false],
  ["unsupported", /incoming flows/i, false],
  ["staff", /browser.*staff/i, false],
  ["occupied", /already have a test call/i, true],
  ["device", /microphone.*connected/i, true],
  ["expired", /previous test call.*expired/i, true],
  ["conflict", /newer revision/i, false],
] as const)("shows a specific recovery for %s", (dialer, message, enabled) => {
  render(<editor.component scenario="default" theme="light" dialer={dialer} />);
  expect(screen.getByRole("alert")).toHaveTextContent(message);
  expect(button("Start call")).toHaveProperty("disabled", !enabled);
  expect(button("Key 1")).toBeDisabled();
});

test("enables blocked playback without redialing or disabling connected controls", () => {
  render(<editor.component scenario="default" theme="light" dialer="playback" />);
  expect(screen.getByRole("alert")).toHaveTextContent(/call continues/i);
  click("Key 1");
  click("Enable sound");
  expect(button("Turn speaker off")).toBeEnabled();
  expect(screen.queryByText(/call continues/i)).toBeNull();
  expect(button("End call")).toBeEnabled();
  expect(screen.getByText("Last key pressed · 1")).toBeVisible();
});

test("a media interruption disables keypad input while hangup stays available", () => {
  render(<editor.component scenario="default" theme="light" dialer="interrupted" />);
  expect(button("Key 1")).toBeDisabled();
  fireEvent.keyDown(button("End call"), { key: "1" });
  expect(screen.getByRole("alert")).toHaveTextContent("Reconnecting audio");
  expect(screen.queryByText(/Last key pressed/)).toBeNull();
  expect(button("End call")).toBeEnabled();
});

test("leaving a clean draft while testing requires ending the call", () => {
  render(<editor.component scenario="default" theme="light" dialer="active" />);
  click("Editor");
  fireEvent.click(screen.getByRole("link", { name: "Back to flows" }));
  expect(screen.getByRole("alertdialog")).toHaveTextContent("End call and leave");
  click("Keep editing");
  expect(button("End call")).toBeEnabled();
});

test("holding Enter on a focused key cannot repeat the native click", () => {
  render(<editor.component scenario="default" theme="light" dialer="active" />);
  expect(fireEvent.keyDown(button("Key 1"), { key: "Enter", repeat: true })).toBe(false);
  expect(fireEvent.keyDown(button("Key 1"), { key: "Enter" })).toBe(true);
});

test("a saved read-only draft cannot bypass editing permissions", () => {
  render(<editor.component scenario="default" theme="light" dialer="ready"
    initialDocument={{ ...dialerDocument(), readOnly: true }} />);
  expect(button("Start call")).toBeDisabled();
  expect(screen.getByRole("alert")).toHaveTextContent(/edit access/i);
});

test("an older save completes before saving the version requested for the call", async () => {
  render(<editor.component scenario="default" theme="light" dialer="editor" />);
  click("Edit flow name");
  fireEvent.change(screen.getByRole("textbox", { name: "Flow name" }), { target: { value: "Walk-ins" } });
  click("Save name");
  fireEvent.keyDown(button("More actions"), { key: "ArrowDown" });
  fireEvent.click(screen.getByRole("menuitem", { name: "Save as draft" }));
  const caller = screen.getByRole("textbox", { name: "Caller name" });
  fireEvent.change(caller, { target: { value: "visitor" } });
  fireEvent.blur(caller);
  click("Dialer");
  click("Start call");
  click("Save draft & Proceed");
  expect(button("Saving draft…")).toBeDisabled();
  await screen.findByRole("button", { name: "End call" }, { timeout: 3500 });
  click("Editor");
  expect(screen.getByRole("textbox", { name: "Caller name" })).toHaveValue("visitor");
  expect(screen.queryByText("Unsaved changes")).toBeNull();
});

test("dropped live events use the standard partial history indicator", () => {
  render(<editor.component scenario="default" theme="light" dialer="incomplete" />);
  expect(screen.getByText("The menu changed before the key arrived")).toBeVisible();
  expect(button("Partial history, Incomplete usage")).toBeVisible();
  expect(button("Call again")).toBeEnabled();
});

test("the unsupported outgoing flow has no invented caller identity", () => {
  render(<editor.component scenario="default" theme="light" dialer="unsupported" />);
  expect(screen.getByRole("region", { name: "Flow dialer" })).not.toHaveTextContent("+1234567890");
});

test("the staff fixture uses a web receiver and a change of receiver unblocks testing", async () => {
  render(<editor.component scenario="default" theme="light" dialer="staff" />);
  click("Editor");
  const handler = screen.getByRole("combobox", { name: "Handled by" });
  expect(handler).toHaveTextContent("desk");
  fireEvent.keyDown(handler, { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: /Reception/ }));
  click("Dialer");
  expect(button("Start call")).toBeEnabled();
});

test("a conflicting draft save keeps Start disabled until the author resolves it", async () => {
  render(<editor.component scenario="new" theme="light" dialer="ready" firstOutcome={{ status: 409, error: { code: "revision_conflict" } }} />);
  click("Start call");
  click("Save draft & Proceed");
  expect(await screen.findByRole("alert", {}, { timeout: 2400 })).toHaveTextContent("Reload");
  expect(button("Start call")).toBeDisabled();
});

test("dismissing the conflict notification never grants admission and returning offers Reload", async () => {
  render(<editor.component scenario="new" theme="light" dialer="ready" firstOutcome={{ status: 409, error: { code: "revision_conflict" } }} />);
  click("Start call");
  click("Save draft & Proceed");
  await screen.findByRole("alert", {}, { timeout: 2400 });
  click("Editor");
  click("Dismiss notification");
  click("Dialer");
  expect(button("Start call")).toBeDisabled();
  click("Editor");
  click("Reload");
  click("Reload latest revision");
  await screen.findByRole("button", { name: "Dialer" });
  click("Dialer");
  expect(button("Start call")).toBeEnabled();
});

function liveProps(): DialerProps {
  return {phase: "active", microphoneMuted: false, speakerMuted: false, theme: "light", flowName: "Draft",
    draft: {editVersion: 1, readOnly: false, dirty: false, busy: false, save: vi.fn()},
    caller: {kind: "webrtc"}, renderEditor: () => null,
    onMicrophone: vi.fn(), onSpeaker: vi.fn(), onPress: vi.fn(), onEdit: vi.fn(), onStart: vi.fn(), onStop: vi.fn()};
}

test("a connected caller waiting for the first observation still has controls", () => {
  render(<FlowDialer {...liveProps()} />);
  expect(screen.getByText("Loading call details…")).toBeVisible();
  expect(screen.queryByText("No test calls yet")).toBeNull();
  expect(button("Key #")).toBeEnabled();
});

test("dialer inspection flags partial usage and omits the intentional absence of audio capture", () => {
  const details = createCallDetailsStore(parseCallInspectionResponse(observation.snapshot));
  render(<FlowDialer {...liveProps()} inspection={{id: observation.run_id, controller: {details}, timeZone: "UTC", usageIncomplete: true}} />);
  expect(screen.queryByText("Audio quality measurements could not be loaded.")).toBeNull();
  click("Incomplete usage");
  expect(screen.getAllByText("Some model or phone usage could not be confirmed.").length).toBeGreaterThan(0);
});

test("the live dialer names its return screen and keeps call controls on Review", () => {
  render(<editor.component scenario="default" theme="light" dialer="active" review="live" />);
  click("Review");
  click("Mute microphone");
  click("Dialer");
  click("Review");
  expect(screen.getByRole("region", { name: "Flow review" })).toBeVisible();
  expect(button("Unmute microphone")).toBeEnabled();
  expect(button("End call")).toBeEnabled();
});

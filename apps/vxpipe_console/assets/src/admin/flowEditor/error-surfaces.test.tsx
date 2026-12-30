import { useState } from "react";
import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { EditorToast } from "./editor-toast";
import { FlowReview } from "./FlowReview";
import { reviewReport } from "./reviewReport";
import { SourceView } from "./source-view";
import { editorFixture } from "./editorFixtures";
import type { SourceIssue } from "./types";
afterEach(() => { cleanup(); vi.useRealTimers(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });
const issue: SourceIssue = { code: "invalid_flow", path: ["participants", "intake", "prompt"], reason: "Prompt is required" };
function Review({ issues, show, open = true }: { issues: SourceIssue[]; show: (path: string[]) => void; open?: boolean }) {
  const report = reviewReport(editorFixture.source, {}, issues);
  return <FlowReview {...report} flowName="Appointment" revision="Draft" initialOpen={open} onShow={show}
    renderEditor={actions => actions} />;
}
test("Review lists operator locations and delegates Show without changing source", () => {
  const show = vi.fn();
  render(<Review issues={[issue, { ...issue, path: ["future"], reason: "Unknown setting" }]} show={show} />);
  expect(screen.getByRole("region", { name: "Flow review" })).toBeVisible();
  expect(screen.getByText("Unknown setting")).toBeVisible();
  fireEvent.click(screen.getByRole("button", { name: "Show Agent intake › Prompt" }));
  expect(show).toHaveBeenCalledWith(issue.path);
});
test("one replaceable toast exposes recovery actions; only success auto-dismisses", () => {
  vi.useFakeTimers();
  const dismiss = vi.fn(); const action = vi.fn();
  const { rerender } = render(<EditorToast feedback={{ tone: "error", message: "Could not save", persistent: true, action: "retry" }} onAction={action} onDismiss={dismiss} />);
  fireEvent.click(screen.getByRole("button", { name: "Retry" })); expect(action).toHaveBeenCalledWith("retry");
  act(() => vi.advanceTimersByTime(10000)); expect(dismiss).not.toHaveBeenCalled();
  rerender(<EditorToast feedback={{ tone: "success", message: "Draft saved", persistent: false }} onAction={action} onDismiss={dismiss} />);
  expect(screen.queryByText("Could not save")).not.toBeInTheDocument();
  act(() => vi.advanceTimersByTime(6000)); expect(dismiss).toHaveBeenCalledOnce();
});
test("Show, Open services and Reload actions retain their meaning", () => {
  const action = vi.fn();
  const { rerender } = render(<EditorToast feedback={null} onAction={action} onDismiss={vi.fn()} />);
  for (const [kind, label] of [["show", "Show"], ["services", "Open services"], ["reload", "Reload"]] as const) {
    rerender(<EditorToast feedback={{ tone: "error", message: "Action failed", persistent: true, action: kind }} onAction={action} onDismiss={vi.fn()} />);
    fireEvent.click(screen.getByRole("button", { name: label })); expect(action).toHaveBeenLastCalledWith(kind);
  }
});
test("source view is read-only and copies and downloads the exact portable source", async () => {
  const copy = vi.fn().mockResolvedValue(undefined); const feedback = vi.fn();
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText: copy } });
  const create = vi.fn<(blob: Blob) => string>(() => "blob:test"); const revoke = vi.fn();
  vi.stubGlobal("URL", { createObjectURL: create, revokeObjectURL: revoke });
  const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {});
  render(<SourceView open onOpenChange={vi.fn()} source={editorFixture.source} onFeedback={feedback} />);
  const text = JSON.stringify(editorFixture.source, null, 2);
  expect(screen.getByRole("textbox", { name: "Flow JSON" })).toHaveValue(text);
  expect(screen.getByRole("textbox", { name: "Flow JSON" })).toHaveAttribute("readonly");
  fireEvent.click(screen.getByRole("button", { name: "Copy JSON" }));
  await waitFor(() => expect(copy).toHaveBeenCalledWith(text));
  expect(screen.getByRole("button", { name: "Copy JSON" })).toHaveTextContent("Copied");
  expect(feedback).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole("button", { name: "Download JSON" }));
  expect(create.mock.calls[0]?.[0]).toBeInstanceOf(Blob);
  expect(click).toHaveBeenCalledOnce(); expect(revoke).toHaveBeenCalledWith("blob:test");
});
test("clipboard failure appears beside the copy action with source retained", async () => {
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText: vi.fn().mockRejectedValue(new Error("denied")) } });
  const feedback = vi.fn();
  render(<SourceView open onOpenChange={vi.fn()} source={editorFixture.source} onFeedback={feedback} />);
  fireEvent.click(screen.getByRole("button", { name: "Copy JSON" }));
  expect(await screen.findByRole("alert")).toHaveTextContent("Copy failed. Select the JSON and copy it manually.");
  expect(feedback).not.toHaveBeenCalled();
  expect(screen.getByRole("textbox", { name: "Flow JSON" })).toHaveValue(JSON.stringify(editorFixture.source, null, 2));
});

test("Review offers an unmapped field a source fallback and restores the opener", async () => {
  render(<Review issues={[{ ...issue, path: ["future"] }]} show={vi.fn()} open={false} />);
  const opener = screen.getByRole("button", { name: "1 issue" });
  opener.focus();
  fireEvent.click(opener);
  expect(screen.getByRole("button", { name: "Show source" })).toBeVisible();
  fireEvent.click(screen.getByRole("button", { name: "Editor" }));
  await waitFor(() => expect(opener).toHaveFocus());
});

test("closing source inspection restores the JSON button", async () => {
  function Harness() {
    const [open, setOpen] = useState(false);
    return <><button onClick={() => setOpen(true)}>JSON</button><SourceView open={open} onOpenChange={setOpen} source={editorFixture.source} onFeedback={vi.fn()} /></>;
  }
  render(<Harness />);
  const opener = screen.getByRole("button", { name: "JSON" }); opener.focus(); fireEvent.click(opener);
  fireEvent.click(screen.getByRole("button", { name: "Close" }));
  await waitFor(() => expect(opener).toHaveFocus());
});

test("guardrail actions distinguish the agent and event and open the selected issue", () => {
  const show = vi.fn();
  const issues = ["before_turn", "after_turn"].map(event => ({
    ...issue, path: ["participants", "intake", "guardrails", event], reason: "Switch to an LLM agent.",
  }));
  render(<Review issues={issues} show={show} />);
  expect(screen.getByRole("button", { name: "Show Agent intake › Before turn" })).toBeVisible();
  fireEvent.click(screen.getByRole("button", { name: "Show Agent intake › After turn" }));
  expect(show).toHaveBeenCalledWith(issues[1]!.path);
});

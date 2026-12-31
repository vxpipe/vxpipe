import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { editorFixture } from "./editorFixtures";
import { FlowSourceSheet, SourceView } from "./source-view";
import { ParticipantSourceView } from "./participant-source";

afterEach(cleanup);

test("the flow sheet delegates download without a source document", () => {
  const download = vi.fn();
  render(<FlowSourceSheet open onOpenChange={vi.fn()} readOnly exportText="{}" download={download} editor="Source" />);
  fireEvent.click(screen.getByRole("button", { name: "Download JSON" }));
  expect(download).toHaveBeenCalledOnce();
});

test("participant JSON indicates an unapplied draft and delegates toggling", () => {
  const onToggle = vi.fn();
  render(<ParticipantSourceView heading="Agent" name="Desk" json hasDraft onToggle={onToggle}
    readOnly={false} editor="JSON draft">Fields</ParticipantSourceView>);
  const toggle = screen.getByRole("button", { name: "Agent JSON" });
  expect(toggle).toHaveTextContent("•");
  expect(screen.queryByText("Fields")).toBeNull();
  fireEvent.click(toggle);
  expect(onToggle).toHaveBeenCalledOnce();
});

test.each(["same", "different", "escaped"])("a duplicate agent key leaves the JSON draft intact (%s)", async kind => {
  const onChange = vi.fn();
  render(<SourceView open onOpenChange={vi.fn()} source={editorFixture.source} catalog={{}}
    onChange={onChange} onFeedback={vi.fn()} />);
  const field = screen.getByRole("textbox", { name: "Flow JSON" }) as HTMLTextAreaElement;
  const before = field.value;
  const original = editorFixture.source.participants.intake!;
  const extra = kind === "different" ? { ...original, name: "Second" } : original;
  const key = kind === "escaped" ? "int\\u0061ke" : "intake";
  const duplicate = before.replace('"intake":', '"' + key + '":' + JSON.stringify(extra) + ',\n    "intake":');
  const line = before.slice(0, before.indexOf('"intake":')).split("\n").length + 1;
  fireEvent.change(field, { target: { value: duplicate } });
  fireEvent.click(screen.getByRole("button", { name: "Apply JSON" }));
  expect(await screen.findByRole("alert")).toHaveTextContent("Duplicate JSON key “intake” on line " + line);
  expect(field).toHaveValue(duplicate);
  expect(field).toHaveAttribute("aria-invalid", "true");
  expect(onChange).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole("button", { name: "Discard JSON changes" }));
  expect(field).toHaveValue(before);
});

import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { FlowEditorHeaderView } from "./editor-header";

afterEach(cleanup);

test("extra header controls preserve the projected Publish action", () => {
  const onPublish = vi.fn();
  render(<FlowEditorHeaderView backHref="/flows" headerActions={<button>Review</button>} publicationStatus="Draft"
    onPublish={onPublish} onSaveDraft={vi.fn()} onEditFlowName={vi.fn()}
    disabled={false} draftDisabled={false} publishDisabled={false} />);
  fireEvent.click(screen.getByRole("button", { name: "Publish" }));
  expect(onPublish).toHaveBeenCalledOnce();
});

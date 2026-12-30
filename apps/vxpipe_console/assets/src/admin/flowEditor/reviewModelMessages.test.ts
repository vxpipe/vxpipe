import { expect, test } from "vitest";
import { reviewDocument } from "./reviewDocument";
import { reviewReport } from "./reviewReport";

const caller = "This flow requires caller speech recognition. Choose a model in Call settings → Models → Speech-to-Text.";

test("saved caller errors use current names while preserving server-only reasons", () => {
  const { source } = reviewDocument("missing");
  source.participants.intake.name = "Welcome desk";
  const issue = { code: "missing_model_selection", path: ["defaults", "capabilities", "speech_to_text"],
    reason: caller + " Required by intake (no native caller transcript), billing (LLM and text-to-speech)." };
  const error = reviewReport(source, {}, [issue]).errors[0];
  expect(error.detail).toContain("Welcome desk (no native caller transcript)");
  expect(error.detail).toContain("Billing (LLM and text-to-speech)");
  expect(error.detail).not.toContain("Scheduling");
  expect(error.originalReason).toBe(issue.reason);
});

test("unknown server causes or removed participants retain the unmodified reason", () => {
  const { source } = reviewDocument("missing");
  for (const suffix of ["billing (additional policy).", "retired (hybrid turn control).", "billing (external turn control). Check the model."]) {
    const issue = { code: "missing_model_selection", path: ["defaults", "capabilities", "speech_to_text"],
      reason: caller + " Required by " + suffix };
    expect(reviewReport(source, {}, [issue]).errors[0].detail).toBe(issue.reason);
  }
});

test("provider requirements list the named agents that need access", () => {
  const { source } = reviewDocument("cost");
  const issue = { code: "provider_credential_unavailable", path: ["defaults", "capabilities", "llm"],
    reason: "No usable credential is available for this provider. Required by billing, support." };
  expect(reviewReport(source, {}, [issue]).errors[0].detail)
    .toBe("No usable credential is available for this provider. Required by Billing and Support.");
});

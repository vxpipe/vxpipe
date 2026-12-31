import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { FlowReview } from "./FlowReview";
import { CostSummary } from "./ReviewCost";
import { previewCost } from "./reviewCostFixtures";
import { reviewDocument, useReviewFixture, type ReviewScenario } from "./reviewFixtures";
import { reviewReport } from "./reviewReport";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { validateSource } from "./validation";

afterEach(cleanup);

function Example({ scenario = "overview", show = vi.fn() }: { scenario?: ReviewScenario; show?: (path: string[]) => void }) {
  const { source } = reviewDocument(scenario);
  const review = useReviewFixture(scenario)(source, validateSource(source));
  return <FlowReview {...review} flowName={source.name!} revision="Saved draft" onShow={show}
    renderEditor={(actions, openErrors) => <><button onClick={openErrors}>Editor issues</button>{actions}</>} />;
}

test("filters findings and opens the exact setting, keeping the editor and review selection", () => {
  const show = vi.fn();
  render(<Example show={show} />);
  const review = screen.getByRole("region", { name: "Flow review" });
  fireEvent.mouseDown(within(review).getByRole("tab", { name: /Warnings/ }), { button: 0 });
  expect(within(review).queryByText("Choose a caller ID (Call from) for this transfer.")).toBeNull();
  fireEvent.click(within(review).getByRole("button", { name: "Show ring time" }));
  expect(show).toHaveBeenCalledWith(["participants", "desk", "connection", "ring_timeout_ms"]);
  fireEvent.click(screen.getByRole("button", { name: "Review" }));
  expect(within(review).getByRole("tab", { name: /Warnings/ })).toHaveAttribute("aria-selected", "true");
  fireEvent.click(within(review).getByRole("button", { name: "Editor" }));
  fireEvent.click(screen.getByRole("button", { name: "Editor issues" }));
  expect(within(review).getByText("Choose a caller ID (Call from) for this transfer.")).toBeVisible();
});

test("shows the range for real agent combinations and groups shared models by capability", () => {
  render(<Example scenario="cost" />);
  expect(screen.getByText("$0.20 - $0.25/min")).toBeVisible();
  expect(screen.queryByRole("spinbutton")).toBeNull();
  const prices = within(screen.getByRole("table", { name: "Model pricing" }));
  expect(prices.getByRole("row", { name: /Gemini 2.5 Flash/ })).toHaveTextContent("Billing, Support");
  expect(prices.getByRole("row", { name: /GPT-5/ })).toHaveTextContent("Scheduling");
  expect(prices.getByRole("row", { name: /Eleven Flash v2.5/ })).toHaveTextContent("Scheduling, Support");
  expect(prices.getByRole("row", { name: /Flux Deepgram/ })).toHaveTextContent("$0.35");
  expect(prices.getByRole("row", { name: /Flux General English/ })).toHaveTextContent("Entire call");
  expect(prices.getByRole("row", { name: /Realtime1-Mini/ })).toHaveTextContent("Reception");
  expect(prices.getByText("Speech-to-speech (STS)")).toHaveAttribute("scope", "rowgroup");
  expect(prices.getByRole("row", { name: /Jev 1.14.0/ })).toHaveTextContent("Billing");
});

test("names staff separately when they share the caller recognizer", () => {
  render(<Example scenario="overview" />);
  fireEvent.click(screen.getByRole("button", { name: "View model prices" }));
  expect(screen.getByRole("row", { name: /Flux General English/ })).toHaveTextContent("Entire call · Front desk");
});

test("shows both token prices with the weekday windows and holiday exception", () => {
  render(<Example scenario="peak" />);
  expect(screen.getByText("$0.19 - $0.25/min")).toBeVisible();
  expect(screen.getByText("Lower when Billing speaks most, higher when Scheduling does.")).toBeVisible();
  const row = screen.getByRole("row", { name: /DeepSeek/ });
  expect(row).toHaveTextContent("Billing, Support");
  expect(row).toHaveTextContent(/Off-peak rate\s*\$0.15 in · \$0.60 out/);
  expect(row).toHaveTextContent(/Peak rate\s*\$0.30 in · \$1.20 out/);
  expect(row).toHaveTextContent(/per 1M tokens/i);
  expect(row).toHaveTextContent("Peak hours · Mon–Fri 01:00–04:00 and 06:00–10:00 UTC");
  expect(row).toHaveTextContent("Except public holidays in China");
  fireEvent.click(screen.getByText("How we estimate"));
  expect(screen.getByText(/peak and off-peak/)).toBeVisible();
  expect(screen.queryByText(/dated price changes/i)).toBeNull();
  expect(screen.getByText(/least and most expensive/)).toBeVisible();
});

test("pairs dated and one-sided changes with the right UTC cutoff", () => {
  render(<Example scenario="dated" />);
  const row = screen.getByRole("row", { name: /Gemini/ });
  expect(row).toHaveTextContent(/Before Jan 1, 2027\s*\$0.75 in · \$3.75 out/);
  expect(row).toHaveTextContent(/From Jan 1, 2027\s*\$1.50 in · \$7.50 out/);
  expect(row).toHaveTextContent("00:00 UTC");
  const decision = screen.getByRole("row", { name: /Jev/ });
  expect(decision).toHaveTextContent(/Before Jan 1, 2027\s*\$0.021 in · \$0.00 out/);
  expect(decision).toHaveTextContent(/From Jan 1, 2027\s*\$0.042 in · \$0.00 out/);
  fireEvent.click(screen.getByText("How we estimate"));
  expect(screen.getByText(/uses Dec 30, 2026 in UTC/)).toBeVisible();
  expect(screen.queryByText(/peak and off-peak/)).toBeNull();
});

test("the live estimate explains the UTC date instead of the sample reference date", () => {
  const cost = previewCost(reviewDocument("dated").source, "dated");
  render(<CostSummary cost={{ ...cost, asOf: undefined, illustrative: false }} />);
  fireEvent.click(screen.getByText("How we estimate"));
  expect(screen.getByText(/today.s UTC date/)).toBeVisible();
  expect(screen.queryByText(/Dec 30/)).toBeNull();
});

test("after a price change, only current rates remain in the table and explanation", () => {
  render(<Example scenario="effective" />);
  expect(screen.getByRole("row", { name: /Gemini/ })).toHaveTextContent("$1.50 in · $7.50 out / 1M tokens");
  expect(screen.getByRole("row", { name: /Jev/ })).toHaveTextContent("$0.042 in · $0.00 out / 1M tokens");
  expect(screen.queryByText(/Before Jan|From Jan/)).toBeNull();
  fireEvent.click(screen.getByText("How we estimate"));
  expect(screen.queryByText(/dated price changes/i)).toBeNull();
});

test("a recurring day of the month reads as a schedule, not a calendar date", () => {
  render(<Example scenario="monthly" />);
  expect(screen.getAllByRole("term").map(term => term.textContent)).toEqual(["Off-peak rate", "Peak rate"]);
  expect(screen.getByRole("row", { name: /Gemini/ })).toHaveTextContent("1st and 15th of each month");
  expect(screen.getByRole("row", { name: /Gemini/ })).toHaveTextContent("UTC");
});

test("a time rule that cannot be described never presents the rate as flat", () => {
  render(<Example scenario="variable" />);
  expect(screen.getByRole("row", { name: /Gemini/ })).toHaveTextContent("Price varies");
  expect(screen.getByRole("row", { name: /GPT-5/ })).toHaveTextContent("$4.00 in");
  expect(screen.getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
});

test("a cold price catalog keeps the inventory and explains why no estimate is available", () => {
  render(<Example scenario="noPrices" />);
  const heading = screen.getByRole("heading", { name: "Estimate unavailable" });
  expect(heading.nextElementSibling).toHaveTextContent("Model prices are not available yet.");
  expect(screen.queryByText("Estimated AI cost")).toBeNull();
  expect(screen.queryByText(/Sample USD rates/)).toBeNull();
  expect(screen.getByRole("row", { name: /Gemini 2.5 Flash/ })).toHaveTextContent("Unknown");
  expect(screen.getByRole("row", { name: /Jev/ })).toHaveTextContent("Billing");
  expect(screen.getByRole("tab", { name: "Errors 0" })).toBeVisible();
});

test("shows available rates but withholds the range if a used model has no price", () => {
  render(<Example scenario="partial" />);
  expect(screen.getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
  expect(screen.getByRole("row", { name: /Eleven Flash v2.5/ })).toHaveTextContent("Unknown");
  expect(screen.getByRole("row", { name: /Jev 1.14.0/ })).toHaveTextContent("$0.042 in · Unknown out / 1M tokens");
  expect(screen.getByRole("row", { name: /Gemini 2.5 Flash/ })).toHaveTextContent("$2.00");
  expect(screen.queryByText("$0.20 - $0.25/min")).toBeNull();
});

test("native speech skips unused default LLM and TTS, retaining the shared caller recognizer once", () => {
  render(<Example scenario="optional" />);
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Cost Preview" }), { button: 0 });
  expect(screen.getByText("$0.22/min")).toBeVisible();
  expect(screen.getByRole("row", { name: /Realtime1-Mini/ })).toHaveTextContent("Reception, Billing");
  expect(screen.queryByText("Gemini 2.5 Flash")).toBeNull();
  expect(screen.queryByText("Flux")).toBeNull();
});

test("optional caller recognition keeps the deliberate choice visible", () => {
  render(<Example scenario="optional" />);
  expect(screen.queryByText("Caller transcription")).toBeNull();
  expect(screen.queryByText("Optional")).toBeNull();
  expect(screen.getByRole("tab", { name: "Warnings 0" })).toBeVisible();
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Cost Preview" }), { button: 0 });
  expect(screen.getByRole("row", { name: /Flux General English/ })).toHaveTextContent("Entire call");
  expect(screen.getByRole("tab", { name: "Errors 0" })).toBeVisible();
});

test("a failed check can be retried from Review", () => {
  render(<Example scenario="failure" />);
  fireEvent.click(screen.getByRole("button", { name: "Try again" }));
  expect(screen.getByRole("tab", { name: "Errors 1" })).toBeVisible();
});

test.each(["loading", "failure"] as const)("known errors stay available during %s", scenario => {
  render(<Example scenario={scenario} />);
  expect(screen.getByRole("tab", { name: "Errors 1" })).toBeVisible();
  expect(screen.getByText("Choose a caller ID (Call from) for this transfer.")).toBeVisible();
});

test("Review groups issue and warning shortcuts with independent destinations and keyboard return", async () => {
  render(<Example scenario="editor" />);
  const nav = within(screen.getByRole("navigation", { name: "Flow tools" }));
  fireEvent.click(nav.getByRole("button", { name: "3 warnings" }));
  expect(screen.getByRole("tab", { name: "Warnings 3" })).toHaveAttribute("aria-selected", "true");
  fireEvent.click(screen.getByRole("button", { name: "Editor" }));
  await vi.waitFor(() => expect(nav.getByRole("button", { name: "3 warnings" })).toHaveFocus());
  fireEvent.click(nav.getByRole("button", { name: "1 issue" }));
  expect(screen.getByRole("tab", { name: "Errors 1" })).toHaveAttribute("aria-selected", "true");
});

test("returning to Review restores the previous Show button and list position", async () => {
  render(<Example />);
  const button = screen.getByRole("button", { name: "Show ring time" });
  button.focus();
  const scroll = document.querySelector(".review-scroll")!;
  scroll.scrollTop = 188;
  fireEvent.click(button);
  scroll.scrollTop = 0;
  fireEvent.click(screen.getByRole("button", { name: "Review" }));
  await vi.waitFor(() => expect(screen.getByRole("button", { name: "Show ring time" })).toHaveFocus());
  expect(scroll.scrollTop).toBe(188);
});

test.each(["external", "hybrid"])("%s turn control warns for only the requiring agent", control => {
  const show = vi.fn();
  function Mixed() {
    const { source } = reviewDocument("optional");
    const agent = source.participants.billing;
    if (agent.type === "agent") agent.capabilities = { speech_to_speech: {
      ...source.defaults!.capabilities!.speech_to_speech!, options: { turn_control: control },
    } };
    const props = useReviewFixture("optional")(source, []);
    return <FlowReview {...props} flowName="Different agents" revision="Draft" onShow={show} renderEditor={() => null} />;
  }
  render(<Mixed />);
  const finding = screen.getByRole("listitem");
  expect(finding).toHaveTextContent(control + " turn control");
  expect(finding).toHaveTextContent("Billing");
  expect(finding).not.toHaveTextContent("Reception");
});

test("an ordinary staff transfer adds no warning to Review", () => {
  render(<Example />);
  expect(screen.queryByRole("button", { name: "Show transfer settings" })).toBeNull();
  expect(screen.getByRole("tab", { name: "All 4" })).toBeVisible();
  expect(screen.getByRole("tab", { name: "Warnings 3" })).toBeVisible();
  expect(screen.getByText("Ring time exceeds the transfer limit")).toBeVisible();
  expect(screen.getByText("Recording pauses for everyone")).toBeVisible();
});

test.each(["overview", "recording"] as const)("the %s summary says that warnings do not block saving or publishing", scenario => {
  render(<Example scenario={scenario} />);
  const status = screen.getByRole("status");
  expect(status).toHaveTextContent("Warnings are for information only. They won’t prevent you from saving or publishing this flow.");
  if (scenario === "overview") expect(status).toHaveTextContent("Resolve the errors before testing or publishing this draft.");
  else expect(status).not.toHaveTextContent("Resolve the errors");
});

test("one actionable warning names the agents that depend on the selected caller STT", () => {
  const show = vi.fn();
  render(<Example scenario="cost" show={show} />);
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Warnings 1" }), { button: 0 });
  const row = screen.getByRole("listitem");
  expect(row).toHaveTextContent("Speech-to-text model is required for Caller");
  expect(row).toHaveTextContent("Billing, Scheduling, and Support");
  expect(row).toHaveTextContent("Flux General English is selected.");
  expect(row).not.toHaveTextContent("Reception");
  expect(screen.queryByText("Caller transcription")).toBeNull();
  fireEvent.click(within(row).getByRole("button", { name: "Show model settings" }));
  expect(show).toHaveBeenCalledWith(["defaults", "capabilities", "speech_to_text"]);
});

test("unknown speech metadata and existing recognition errors never generate redundant warnings", () => {
  const { source } = reviewDocument("optional");
  expect(reviewReport(source, {}, []).warnings).toEqual([]);
  const catalog = structuredClone(modelCatalogFixture);
  catalog.speech_to_speech!.fish_audio[0].requires_input_stt = true;
  expect(reviewReport(source, catalog, []).warnings).toHaveLength(1);
  const issue = { code: "invalid_flow", reason: "Check this model", path: ["defaults", "capabilities", "speech_to_text", "model"] };
  expect(reviewReport(source, catalog, [issue]).warnings).toEqual([]);
  delete source.defaults!.capabilities!.speech_to_text;
  expect(reviewReport(source, catalog, []).warnings).toEqual([]);
});

test("standard LLM recognition needs no dependency warning, and an override links to its own source", () => {
  const { source } = reviewDocument("cost");
  const intake = source.participants.intake;
  if (intake.type !== "agent") throw new Error("Missing speech agent");
  intake.model_type = "llm";
  expect(reviewReport(source, modelCatalogFixture, []).warnings).toEqual([]);
  intake.model_type = "speech_to_speech";
  const model = { provider: "custom", model: "selected", credential_name: "reception", options: { mode: "stream" } };
  source.participants.caller.capabilities = { speech_to_text: { ...model } };
  expect(reviewReport(source, modelCatalogFixture, []).warnings).toMatchObject([
    { path: ["participants", "caller", "capabilities", "speech_to_text"], action: "Show source" },
  ]);
  expect(source.participants.caller.capabilities.speech_to_text).toEqual(model);
  delete source.defaults!.capabilities!.speech_to_text;
  const issues = validateSource(source);
  expect(issues.some(issue => issue.code === "missing_model_selection")).toBe(true);
  expect(reviewReport(source, modelCatalogFixture, issues).warnings).toEqual([]);
});

test("the missing caller STT example lists the error once and opens the affected setting", () => {
  const show = vi.fn();
  render(<Example scenario="missing" show={show} />);
  expect(screen.getByRole("tab", { name: "Errors 1" })).toBeVisible();
  expect(screen.getByRole("tab", { name: "Warnings 0" })).toBeVisible();
  const reason = screen.getByText(/Choose a model in Call settings/);
  expect(screen.getByText(/Speech-to-text model is required for Caller/)).toBeVisible();
  expect(reason).toHaveTextContent("Billing, Scheduling, and Support");
  fireEvent.click(within(reason.closest("li")!).getByRole("button"));
  expect(show).toHaveBeenCalledWith(["defaults", "capabilities", "speech_to_text"]);
});

test.each(["overview", "cost", "free"] as const)("the %s estimate has its own heading above the price", scenario => {
  render(<Example scenario={scenario} />);
  const region = screen.getByRole("region", { name: "Estimated AI cost" });
  const label = within(region).getByRole("heading", { name: "Estimated AI cost", level: 2 });
  expect(label.nextElementSibling).toHaveTextContent(scenario === "free" ? "$0.00/min" : "$0.20 - $0.25/min");
  expect(screen.getByRole("tab", { name: "Cost Preview" })).toBeVisible();
});

test("an unavailable estimate has a single named heading followed by the reason on all four tabs", () => {
  render(<Example scenario="missing" />);
  for (const name of [/^All/, /^Errors/, /^Warnings/, /^Cost Preview/]) {
    fireEvent.mouseDown(screen.getByRole("tab", { name }), { button: 0 });
    expect(screen.getByRole("tab", { name })).toHaveAttribute("aria-selected", "true");
    const region = screen.getByRole("region", { name: "Estimate unavailable" });
    const heading = within(region).getByRole("heading", { name: "Estimate unavailable", level: 2 });
    expect(heading.nextElementSibling).toHaveTextContent("We don’t have enough pricing or usage details to estimate a minute.");
    expect(screen.queryByText("Estimated AI cost")).toBeNull();
  }
});

test("caller warnings and errors follow participant names in both directions", () => {
  const { source } = reviewDocument("cost");
  source.participants.caller.name = "Patient";
  const report = () => reviewReport(source, modelCatalogFixture, validateSource(source));
  expect(report().warnings[0].title).toBe("Speech-to-text model is required for Patient");
  delete source.defaults!.capabilities!.speech_to_text;
  expect(report().errors[0].title).toBe("Speech-to-text model is required for Patient");
  const outgoing = { ...source, incoming_call: undefined, outgoing_call: { callee: "caller", handled_by: "intake" } };
  delete outgoing.participants.caller.name;
  expect(reviewReport(outgoing, modelCatalogFixture, validateSource(source)).errors[0].title)
    .toBe("Speech-to-text model is required for Callee");
});

test("model requirements use the names and capabilities people see in the editor", () => {
  const { source } = reviewDocument("cost");
  const issue = { code: "missing_model_selection", path: ["defaults", "capabilities", "text_to_speech"],
    reason: "billing requires text_to_speech for agent replies. support requires text_to_speech for agent replies." };
  const [error] = reviewReport(source, modelCatalogFixture, [issue]).errors;
  expect(error.title).toBe("Text-to-speech model is required for Billing and Support");
  expect(error.detail).not.toContain("text_to_speech");
  expect(error.path).toEqual(issue.path);
  expect(issue.reason).toContain("billing requires text_to_speech");
});

test("a server reason with extra information stays intact in Review", () => {
  const { source } = reviewDocument("cost");
  const issue = { code: "missing_model_selection", path: ["defaults", "capabilities", "llm"],
    reason: "billing requires llm for agent replies. Check the published voice before retrying." };
  expect(reviewReport(source, modelCatalogFixture, [issue]).errors[0].detail).toBe(issue.reason);
});

test("translated model errors preserve distinct server reasons for returning to the right finding", () => {
  const { source } = reviewDocument("cost");
  const path = ["defaults", "capabilities", "llm"];
  const issues = ["billing", "support"].map(key => ({ code: "missing_model_selection", path, reason: key + " requires llm for agent replies." }));
  const report = reviewReport(source, modelCatalogFixture, issues);
  render(<FlowReview {...report} flowName="Appointments" revision="Draft" initialOpen onShow={vi.fn()} renderEditor={() => null} />);
  const [first, second] = screen.getAllByRole("listitem").map(row => within(row).getByRole("button").dataset.finding);
  expect(first).toContain(issues[0].reason);
  expect(second).toContain(issues[1].reason);
  expect(screen.getByText(/Language model is required for Billing/)).toBeVisible();
});

test("transfer advice follows the staff member's display name", () => {
  function ExampleWithRename() {
    const { source } = reviewDocument("overview");
    source.participants.desk.name = "Admissions";
    const props = useReviewFixture("overview")(source, []);
    return <FlowReview {...props} flowName="Appointments" revision="Draft" onShow={vi.fn()} renderEditor={() => null} />;
  }
  render(<ExampleWithRename />);
  for (const action of ["Show ring time", "Show recording settings"]) {
    const row = screen.getByRole("button", { name: action }).closest("li");
    expect(row).toHaveTextContent("Admissions");
    expect(row).not.toHaveTextContent("Front desk");
  }
});

test("keeps an unavailable model's exact ID, provider and users beside Unknown", () => {
  render(<Example scenario="unknown" />);
  const row = screen.getByRole("row", { name: /retired\/scheduler-v1/ });
  expect(row).toHaveTextContent("Scheduling");
  expect(within(row).getByRole("cell", { name: "Unknown OpenAI retired/scheduler-v1" })).toBeVisible();
  expect(within(row).getByRole("cell", { name: "Unknown" })).toBeVisible();
  expect(screen.getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
});

test("an unavailable speech feed leaves language and Decisions rates visible without extra findings", () => {
  render(<Example scenario="noSpeechPrices" />);
  expect(screen.getByRole("row", { name: /Jev 1.14.0/ })).toHaveTextContent("$0.042 in · $0.00 out / 1M tokens");
  expect(screen.getByRole("row", { name: /Gemini 2.5/ })).toHaveTextContent("$2.00 in");
  expect(screen.getByRole("row", { name: /Flux General English/ })).toHaveTextContent("Unknown");
  expect(screen.getByRole("tab", { name: "Errors 0" })).toBeVisible();
  expect(screen.getByRole("tab", { name: "Warnings 1" })).toBeVisible();
  expect(screen.getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
});

test("free speech and caller streams have explicit zero rates and a zero total", () => {
  render(<Example scenario="free" />);
  expect(screen.getByText("$0.00/min")).toBeVisible();
  expect(screen.getAllByText("$0.00 / min")).toHaveLength(2);
  expect(screen.queryByText("Unknown")).toBeNull();
});

test("explains the Decisions token allowance for the priced example", () => {
  render(<Example scenario="cost" />);
  fireEvent.click(screen.getByText("How we estimate"));
  expect(screen.getByText(/two Decisions checks with 120 input and 12 output tokens each/)).toBeVisible();
});

test("keeps a missing required caller model in the inventory and the error in Errors", () => {
  render(<Example scenario="missing" />);
  expect(screen.getByText("Speech-to-text model is required for Caller")).toBeVisible();
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Cost Preview" }), { button: 0 });
  const row = screen.getByRole("row", { name: /Speech-to-text \(STT\)/ });
  expect(row).toHaveTextContent("Entire call");
  expect(within(row).getAllByRole("cell", { name: "Unknown" })).toHaveLength(2);
  expect(screen.getByRole("heading", { name: "Estimate unavailable" })).toBeVisible();
});

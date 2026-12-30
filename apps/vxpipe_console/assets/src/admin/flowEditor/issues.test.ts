import { expect, test } from "vitest";
import { editorFixture } from "./editorFixtures";
import { validateSource } from "./validation";
import { backendIssue, backendIssues, issueCounts, mergeBackendIssues, mergeIssues, retainBackendIssue } from "./issues";
import type { SourceIssue } from "./types";
const source = editorFixture.source;
const prompt: SourceIssue = { code: "invalid_flow", path: ["participants", "intake", "prompt"], reason: "Prompt is required" };

test("counts place entry, settings and participant issues on their node and tab", () => {
  const issues = [prompt, { ...prompt, path: ["participants", "caller", "connection", "service"] }, { ...prompt, path: ["defaults", "capabilities", "text_to_speech"] }, { ...prompt, path: ["future_field"] }];
  expect(issueCounts(source, issues)).toEqual({ nodes: { intake: 1, $entry: 1, $settings: 2 }, tabs: { intake: { prompt: 1 }, $settings: { connection: 1, defaults: 1 } } });
});
test("an entry error fixed in whole-call JSON also marks the Entry node", () => {
  const issue = { ...prompt, path: ["participants", "caller", "description"] };
  expect(issueCounts(source, [issue]).nodes.$entry).toBe(1);
});

test("a repeated backend issue appears once, while distinct reasons remain", () => {
  expect(mergeIssues([prompt], { reason: prompt.reason, path: prompt.path, code: prompt.code })).toEqual([prompt]);
  expect(mergeIssues([prompt], { ...prompt, reason: "Policy rejected this prompt" })).length(2);
});
test("backend field errors survive unrelated edits and clear when their value changes", () => {
  const next = structuredClone(source); next.name = "Renamed";
  expect(retainBackendIssue(prompt, source, next)).toEqual(prompt);
  next.participants.intake = { type: "agent", prompt: "Help the caller" };
  expect(retainBackendIssue(prompt, source, next)).toBeUndefined();
});
test("editing inside an errored collection clears it, and unknown paths persist", () => {
  const next = structuredClone(source); delete next.participants.intake;
  expect(retainBackendIssue({ ...prompt, path: ["participants"] }, source, next)).toBeUndefined();
  const unknown = { ...prompt, path: ["future_field"] };
  expect(retainBackendIssue(unknown, source, next)).toEqual(unknown);
});
test("field error state excludes network, permission, conflict and malformed-request outcomes", () => {
  for (const code of ["authoring_forbidden", "revision_conflict", "flow_not_found", "invalid_request", "flow_authoring_unavailable"]) {
    expect(backendIssue(source, { status: 403, error: { ...prompt, code } })).toBeUndefined();
  }
  expect(backendIssue(source, { status: 422, error: prompt })).toEqual(prompt);
  expect(backendIssue(source, { status: 401, error: prompt })).toBeUndefined();
});
test("private-material errors never display the backend reason or source value", () => {
  const issue = backendIssue(source, { status: 422, error: { code: "private_flow_material", path: prompt.path, reason: "secret-value" } });
  expect(issue?.reason).toBe("Remove credentials or secrets from Agent intake › Prompt");
  expect(JSON.stringify(issue)).not.toContain("secret-value");
});

test("a rejected publish exposes every recognized draft issue with its field path", () => {
  const missing: SourceIssue = { code: "missing_model_selection", path: ["defaults", "capabilities", "text_to_speech"], reason: "agent requires text_to_speech for agent replies." };
  const entry: SourceIssue = { code: "missing_model_selection", path: ["participants", "__entry__", "opening"], reason: "__entry__ needs an opening voice." };
  const result = { status: 409, error: { code: "flow_not_publishable", path: missing.path, reason: missing.reason, validationErrors: [missing, entry] } };
  expect(backendIssues(source, result)).toEqual([missing, entry]);
  expect(mergeBackendIssues([prompt], [missing, entry])).toEqual([prompt, missing, entry]);
  expect(mergeBackendIssues([missing], [missing, entry])).toEqual([missing, entry]);
});

test("merging keeps every backend consumer on a shared path without duplicating a client finding", () => {
  const ttsPath = ["defaults", "capabilities", "text_to_speech"];
  const first: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "intake requires text_to_speech for agent replies." };
  const second: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "specialist briefing requires text_to_speech." };
  const client: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "intake requires text_to_speech for agent replies." };
  expect(mergeBackendIssues([client], [first, second])).toEqual([first, second]);
  expect(mergeBackendIssues([], [first, second])).toEqual([first, second]);
});

test("merging keeps distinct client consumers alongside retained backend consumers", () => {
  const ttsPath = ["defaults", "capabilities", "text_to_speech"];
  const backend: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "bbb requires text_to_speech for agent replies." };
  const clientB: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "bbb requires text_to_speech for agent replies." };
  const clientC: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "ccc requires text_to_speech for agent replies." };
  expect(mergeBackendIssues([clientB, clientC], [backend])).toEqual([clientC, backend]);
});

test("partial correction retains only still-applicable consumers", () => {
  const ttsPath = ["defaults", "capabilities", "text_to_speech"];
  const before = structuredClone(source);
  const next = structuredClone(source);
  const retained = (reason: string) => ({ code: "missing_model_selection", path: ttsPath, reason });
  const backendA = retained("aaa requires text_to_speech for agent replies.");
  const backendB = retained("bbb requires text_to_speech for agent replies.");
  // Overlapping: bbb still missing, aaa fixed.
  const clientOverlapping = [retained("bbb requires text_to_speech for agent replies."), retained("ccc requires text_to_speech for agent replies.")];
  expect(retainBackendIssue(backendA, before, next, clientOverlapping)).toBeUndefined();
  expect(retainBackendIssue(backendB, before, next, clientOverlapping)).toEqual(backendB);
  expect(mergeBackendIssues(clientOverlapping, [backendB]).map((i) => i.reason).sort()).toEqual(clientOverlapping.map((i) => i.reason).sort());
  // Nonoverlapping: guardrail consumer at a different path is independent.
  const decisionsPath = ["defaults", "capabilities", "decisions"];
  const guardrail: SourceIssue = { code: "missing_model_selection", path: decisionsPath, reason: "intake requires decisions for guardrails." };
  expect(retainBackendIssue(guardrail, before, next, clientOverlapping)).toBeUndefined();
  expect(retainBackendIssue(guardrail, before, next, [guardrail])).toEqual(guardrail);
});

test("draft retention follows client applicability while single-field failures keep value retention", () => {
  const ttsPath = ["defaults", "capabilities", "text_to_speech"];
  const draft: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "intake requires text_to_speech for agent replies." };
  const service: SourceIssue = { code: "provider_credential_unavailable", path: ["defaults", "capabilities", "llm"], reason: "No usable google credential" };
  const matchingClient: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "intake requires text_to_speech for agent replies." };
  const otherConsumer: SourceIssue = { code: "missing_model_selection", path: ttsPath, reason: "bbb requires text_to_speech for agent replies." };
  expect(retainBackendIssue(draft, source, source, [matchingClient])).toEqual(draft);
  expect(retainBackendIssue(draft, source, source, [otherConsumer])).toBeUndefined();
  expect(retainBackendIssue(draft, source, source, [])).toBeUndefined();
  const next = structuredClone(source); next.name = "Renamed";
  expect(retainBackendIssue(service, source, next)).toEqual(service);
  next.participants.intake = { type: "agent", prompt: "Help the caller" };
  expect(retainBackendIssue(service, source, next)).toEqual(service);
});

test("an Entry opening draft deduplicates on code, path and reason", () => {
  const doc = structuredClone(source);
  (doc.participants as Record<string, unknown>).__entry__ = { type: "entry", opening: { type: "text", text: "Welcome." } };
  if (doc.defaults?.capabilities) delete doc.defaults.capabilities.text_to_speech;
  const client = validateSource(doc).filter((issue) => JSON.stringify(issue.path) === JSON.stringify(["participants", "__entry__", "opening"]));
  expect(client).toHaveLength(1);
  const persisted: SourceIssue = { code: "missing_model_selection", path: ["participants", "__entry__", "opening"], reason: client[0]!.reason };
  expect(mergeBackendIssues(client, [persisted])).toEqual([persisted]);
  expect(mergeIssues(client, persisted)).toEqual([persisted]);
  expect(retainBackendIssue(persisted, doc, doc, client)).toEqual(persisted);
  expect(issueCounts(doc, mergeBackendIssues(client, [persisted]))).toEqual(issueCounts(doc, [persisted]));
});

test("unknown validation entries use safe copy, and a private reason never leaks through the aggregate", () => {
  const listed = backendIssues(source, { status: 409, error: {
    code: "flow_not_publishable", reason: "do not render this", validationErrors: [
      { code: "future_validation", reason: "sensitive", path: ["hidden"] },
      { code: "private_flow_material", reason: "sensitive" },
      { code: "opening_model_conflict", reason: "Check the opening." },
    ],
  } });
  expect(listed).toHaveLength(3);
  expect(listed[0]?.path).toEqual([]);
  expect(JSON.stringify(listed)).not.toMatch(/sensitive|do not render|hidden/);
  expect(listed[2]?.reason).toBe("Check the opening.");
});

test("server caller details and grouped consumer reasons replace just the matching local rows", () => {
  const caller = { code: "missing_model_selection", path: ["defaults", "capabilities", "speech_to_text"],
    reason: "This flow requires caller speech recognition. Choose a model in Call settings → Models → Speech-to-Text." };
  const full = { ...caller, reason: caller.reason + " Required by intake (LLM)." };
  const model = (key: string) => ({ code: "missing_model_selection", path: ["defaults", "capabilities", "llm"],
    reason: key + " requires llm for agent replies." });
  const grouped = { ...model("a"), reason: model("a").reason + " " + model("b").reason };
  expect(mergeBackendIssues([caller, model("a"), model("b"), model("c")], [full, grouped])).toEqual([model("c"), full, grouped]);
  expect(retainBackendIssue(grouped, source, source, [model("a"), model("b")])).toEqual(grouped);
  expect(retainBackendIssue(grouped, source, source, [model("b")])).toBeUndefined();
});

test("only equivalent caller ID copy deduplicates at a shared path", () => {
  const item = { code: "caller_id_required", path: ["participants", "desk", "connection", "caller_id"],
    reason: "Choose a caller ID for this connection." };
  const other = { ...item, reason: "A second requirement applies." };
  const browser = { ...item, reason: "Choose a caller ID (Call from) for this transfer." };
  expect(mergeBackendIssues([browser], [item, other])).toEqual([item, other]);
});

test("transfer errors follow effective turn control even when the transfer path is unchanged", () => {
  const edge = { code: "unsupported_call_plan", path: ["participants", "intake", "transfers", "0"],
    reason: "speech uses hybrid turn control. Only the initial handler can receive caller activity. Choose a provider-controlled destination." };
  const doc = structuredClone(source);
  if (doc.participants.intake.type === "agent") doc.participants.intake.transfers = ["speech"];
  doc.participants.speech = { type: "agent", prompt: "Help with reception.", model_type: "speech_to_speech" };
  doc.defaults!.capabilities!.speech_to_speech = { provider: "test", model: "live", options: { turn_control: "hybrid" } };
  const fixed = structuredClone(doc);
  fixed.defaults!.capabilities!.speech_to_speech!.options = { turn_control: "provider" };
  expect(retainBackendIssue(edge, doc, { ...doc, name: "Changed" })).toEqual(edge);
  expect(retainBackendIssue(edge, doc, fixed)).toBeUndefined();
  const unrelated = { ...edge, reason: "Another transfer rule." };
  expect(retainBackendIssue(unrelated, doc, fixed)).toEqual(unrelated);
});

test("removing the named Data request clears the model's notice error, including a late failure", () => {
  const doc = structuredClone(source);
  doc.defaults!.model_type = "speech_to_speech";
  doc.defaults!.capabilities!.speech_to_speech = { provider: "google", model: "duplex" };
  const intake = doc.participants.intake;
  if (intake.type === "agent") intake.tools = { data_request: { type: "platform", tool: "data_request" } };
  const issue = { code: "unsupported_call_plan", path: ["defaults", "capabilities", "speech_to_speech"],
    reason: "The data_request tool on intake needs private notices during a call. Choose another speech model or remove the tool." };
  const fixed = structuredClone(doc);
  if (fixed.participants.intake.type === "agent") delete fixed.participants.intake.tools!.data_request;
  expect(retainBackendIssue(issue, doc, { ...doc, name: "Changed" })).toEqual(issue);
  expect(retainBackendIssue(issue, doc, fixed)).toBeUndefined();
});

test("caller STT retains the other agent when a model override resolves one requirement", () => {
  const doc = structuredClone(source);
  delete doc.defaults!.capabilities!.speech_to_text;
  doc.defaults!.model_type = "speech_to_speech";
  doc.defaults!.capabilities!.speech_to_speech = { provider: "test", model: "needs-input" };
  doc.participants.other = { type: "agent", prompt: "Help the caller." };
  const reason = "This flow requires caller speech recognition. Choose a model in Call settings → Models → Speech-to-Text.";
  const first = reason + " Required by intake (no native caller transcript)";
  const issue = { code: "missing_model_selection", path: ["defaults", "capabilities", "speech_to_text"],
    reason: first + ", other (no native caller transcript)." };
  const changed = structuredClone(doc);
  changed.participants.other.capabilities = { speech_to_speech: { provider: "test", model: "native" } };
  expect(retainBackendIssue(issue, doc, changed, [])).toEqual({ ...issue, reason: first + "." });
});

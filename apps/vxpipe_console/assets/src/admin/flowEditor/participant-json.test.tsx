import { useState } from "react";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, test } from "vitest";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { AgentInspector } from "./agent-inspector";
import { HumanInspector } from "./human-inspector";
import { editorFixture } from "./editorFixtures";
import { parseSourceJson } from "./source-json";
import { applyJson } from "./json-edits";
import { serializeSource } from "./source";
import type { SourceDocument } from "./types";

afterEach(cleanup);

test("pasted flow and agent selections use one editable language model field", () => {
  const selection = { provider: "fixture", model: "test", provider_options: { model_inference: "keep" } };
  const capabilities = { model_inference: selection };
  const agent = { ...editorFixture.source.participants.intake, capabilities, prompt: "model_inference".repeat(10) };
  const input = { ...editorFixture.source, defaults: { ...editorFixture.source.defaults, capabilities }, participants: { ...editorFixture.source.participants, intake: agent } };
  const flow = applyJson(editorFixture, JSON.stringify(input));
  expect(flow.source.defaults?.capabilities).toEqual({ llm: selection });
  for (const edited of [flow, applyJson(editorFixture, JSON.stringify(agent), "intake")]) {
    expect(edited.source.participants.intake).toMatchObject({ capabilities: { llm: selection }, prompt: agent.prompt });
  }
  const ambiguous = { ...agent, capabilities: { ...capabilities, llm: selection } };
  expect(() => applyJson(editorFixture, JSON.stringify(ambiguous), "intake")).toThrow(/duplicated/);
});
function Harness({ kind = "agent", initial = editorFixture }: { kind?: "agent" | "human"; initial?: SourceDocument }) {
  const [document, onChange] = useState(() => structuredClone(initial));
  const props = { document, onChange, catalog: modelCatalogFixture, lookups: { telephonyServices: [], credentialNames: {}, mcpIntegrations: [] } };
  return <div style={{ height: 800 }}>{kind === "agent" ? <AgentInspector {...props} participantKey="intake" /> : <HumanInspector {...props} participantKey="specialist" />}<output data-testid="source">{serializeSource(document)}</output></div>;
}
const click = (name: string) => fireEvent.click(screen.getByRole("button", { name }));
const fill = (value: string) => fireEvent.change(screen.getByRole("textbox", { name: "Agent JSON" }), { target: { value } });
const source = () => parseSourceJson(screen.getByTestId("source").textContent!) as SourceDocument["source"];

test("participant JSON edits only that participant and preserves exact option integers", () => {
  render(<Harness />); click("Agent JSON");
  const participant = { ...editorFixture.source.participants.intake, prompt: "Updated prompt: Help callers schedule appointments. Ask one clear question at a time, confirm their preferred date, and explain what happens next.", capabilities: { llm: { provider: "google", model: "gemini-2.5-flash", options: { limit: "EXACT" }, provider_options: { nested: [true, null] } } } };
  fill(JSON.stringify(participant).replace('"EXACT"', '9007199254740993'));
  expect(source()).toEqual(editorFixture.source);
  click("Apply JSON");
  expect(source()).toEqual({ ...editorFixture.source, participants: { ...editorFixture.source.participants, intake: { ...participant, capabilities: { ...participant.capabilities, llm: { ...participant.capabilities.llm, options: { limit: 9007199254740993n } } } } } });
  click("Agent JSON");
  expect(screen.getByRole("textbox", { name: "Prompt" })).toHaveValue("Updated prompt: Help callers schedule appointments. Ask one clear question at a time, confirm their preferred date, and explain what happens next.");
});

test("invalid JSON and invalid participant fields retain source and explain the problem", () => {
  render(<Harness />); click("Agent JSON"); fill('{'); click("Apply JSON");
  expect(screen.getByRole("alert")).toHaveTextContent("valid JSON");
  fill(JSON.stringify({ type: "agent", prompt: "" })); click("Apply JSON");
  expect(screen.getByRole("alert")).toHaveTextContent("prompt");
  expect(source()).toEqual(editorFixture.source);
  click("Discard JSON changes");
  expect(screen.getByRole("textbox", { name: "Agent JSON" })).toHaveValue(JSON.stringify(editorFixture.source.participants.intake, null, 2));
});

test("human destination sidebar provides participant JSON and a Media tab", () => {
  render(<Harness kind="human" />);
  expect(screen.getByRole("tab", { name: "Media" })).toBeInTheDocument();
  click("Agent JSON");
  const key = "specialist";
  const next = { ...editorFixture.source.participants[key], description: "JSON description" };
  fill(JSON.stringify(next)); click("Apply JSON");
  expect(source().participants[key]).toEqual(next);
});

test("historical participant JSON is viewable and read-only", () => {
  render(<Harness initial={{ ...editorFixture, readOnly: true }} />); click("Agent JSON");
  expect(screen.getByRole("textbox", { name: "Agent JSON" })).toHaveAttribute("readonly");
  expect(screen.queryByRole("button", { name: "Apply JSON" })).not.toBeInTheDocument();
});


test("full JSON cannot change the chosen call direction", () => {
  const outgoing = structuredClone(editorFixture);
  delete outgoing.source.incoming_call;
  outgoing.source.outgoing_call = { callee: "caller", handled_by: "intake" };
  outgoing.source.participants.caller = { type: "human", connection: { service: "office", mode: "dial", admission: "start_call" } };
  expect(() => applyJson(editorFixture, serializeSource(outgoing))).toThrow("Call direction cannot be changed");
  expect(() => applyJson(outgoing, serializeSource(editorFixture))).toThrow("Call direction cannot be changed");
});

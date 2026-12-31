import { StrictMode } from "react";
import { createMemoryRouter, RouterProvider } from "react-router";
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { FlowEditorRoute } from "./FlowEditorRoute";
import { rename, reply, saveDraft, stored, transport, writeInitialPrompt } from "./test/flowEditorHttp";
import type { FlowCanvasProps } from "./admin/flowEditor/flow-canvas";
import { openBrowserMedia } from "./admin/flowEditor/dialer/media";
import { connected, observation, preparation, runId, started } from "./admin/flowEditor/dialer/testFixtures";

vi.mock("./admin/flowEditor/flow-canvas", () => ({
  FlowCanvas: ({onSelectNode}: FlowCanvasProps) => <button onClick={() => onSelectNode("p2")}>Select Agent</button>,
}));
vi.mock("./admin/flowEditor/dialer/media", async original => ({
  ...await original<typeof import("./admin/flowEditor/dialer/media")>(),
  openBrowserMedia: vi.fn(),
}));

afterEach(() => { cleanup(); vi.clearAllMocks(); });
const click = (name: string) => fireEvent.click(screen.getByRole("button", {name}));
const back = "/admin/tenants/AAAAAAAAAAAAAAAA/flows";
const id = "741";
const prefix = "/admin/api/tenants/AAAAAAAAAAAAAAAA/flows/741/dialer/";
function mounted(flow = id, canEdit = true) {
  const fetch = transport(canEdit);
  const normally = fetch.getMockImplementation()!;
  const prepared = {...preparation, revision: 2};
  const live = {...connected, revision: 2};
  const agent = {microphone: vi.fn(), speaker: vi.fn(), expectReady: vi.fn()};
  const operations: string[] = [];
  let ended = false;
  let offered = false;
  vi.mocked(openBrowserMedia).mockImplementation(async (_signal, handle) => {
    operations.push("mic");
    return {...agent, connect: async exchange => {
      await exchange("offer");
      handle({type: "connected"});
    }};
  });
  fetch.mockImplementation((input, init) => {
    const path = String(input).split("?")[0];
    if (path === "/api/tenants/AAAAAAAAAAAAAAAA/flows" && init?.method === "POST") {
      operations.push("save");
      return reply({flow: {...stored, flow_id: id}}, 201);
    }
    if (path === "/api/tenants/AAAAAAAAAAAAAAAA/flows/741") {
      return reply({flow: {...stored, flow_id: id}});
    }
    if (!path.startsWith(prefix)) return normally(input, init);
    const operation = path.slice(prefix.length);
    operations.push(operation);
    switch (operation) {
      case "prepare": return reply(prepared);
      case "start": return reply({...started, revision: 2});
      case "offer": offered = true; return reply({type: "answer", sdp: "answer"});
      case "status": return reply(offered ? live : {...live, media_confirmed: false, media: "awaiting_offer", activation_id: null});
      case "press": return reply({status: "applied"});
      case "observe": {
        const {snapshot} = observation;
        return reply(!ended ? observation : {...observation, revision: 2, cursor: 2, snapshot: {...snapshot,
          call: {...snapshot.call, state: "ended", terminal_reason: "hangup"}}});
      }
      case "stop": ended = true; return reply({...live, state: "ended", reason: "hangup"});
      case "leave": case "discard": return reply({});
      default: return reply({}, 400);
    }
  });
  const router = createMemoryRouter([
    {path: "/admin/tenants/:tenantKey/flows/:flowId", element: <FlowEditorRoute csrfToken="csrf" fetchImpl={fetch} />},
    {path: back, element: <main>Flow directory</main>},
  ], {initialEntries: [back + "/" + flow]});
  const view = render(<StrictMode><RouterProvider router={router} /></StrictMode>);
  const released = () => vi.mocked(openBrowserMedia).mock.calls[0]?.[0].aborted;
  return {fetch, router, view, operations, agent, released};
}

const dialer = () => within(screen.getByRole("region", {name: "Flow dialer"}));

async function start(confirmDraft = false) {
  const tools = within(await screen.findByRole("navigation", {name: "Flow tools"}));
  fireEvent.click(await tools.findByRole("button", {name: "Dialer"}));
  fireEvent.click(dialer().getByRole("button", {name: "Start call"}));
  if (confirmDraft) click("Save draft & Proceed");
  await dialer().findByRole("button", {name: "End call"});
}

test("starting a new flow saves once, replaces /new and keeps the private peer across editing and review", async () => {
  const f = mounted("new");
  await screen.findByRole("button", {name: "Select Agent"});
  rename("Help desk");
  writeInitialPrompt();
  await start(true);
  expect(f.router.state.location.pathname).toBe(back + "/" + id);
  expect(f.operations.slice(0, 7)).toEqual(["save", "prepare", "mic", "start", "status", "offer", "status"]);
  expect(f.operations).toContain("observe");
  fireEvent.click(dialer().getByRole("button", {name: "Key 1"}));
  await dialer().findByText("Key 1 applied.");
  fireEvent.click(dialer().getByRole("button", {name: "Editor"}));
  const tools = () => within(screen.getByRole("navigation", {name: "Flow tools"}));
  expect(tools().getByRole("button", {name: "Dialer"})).toHaveTextContent("Live");
  fireEvent.keyDown(screen.getByRole("button", {name: "Select Agent"}), {key: "6"});
  fireEvent.click(tools().getByRole("button", {name: "Mute microphone"}));
  expect(f.agent.microphone).toHaveBeenCalledWith(true);
  fireEvent.click(tools().getByRole("button", {name: "Dialer"}));
  expect(f.released()).toBe(false);
  expect(f.operations.filter(action => action === "press")).toHaveLength(1);
  fireEvent.click(dialer().getByRole("button", {name: "End call"}));
  await dialer().findByRole("button", {name: "Call again"});
  expect(f.released()).toBe(true);
  fireEvent.click(dialer().getByRole("button", {name: "Editor"}));
  fireEvent.click(tools().getByRole("button", {name: "Dialer"}));
  expect(screen.getByText("Previous call")).toBeVisible();
  expect(screen.queryByText(runId)).toBeNull();
  const privateCalls = f.fetch.mock.calls.filter(([url]) => String(url).startsWith(prefix));
  const bodies = privateCalls.map(([,init]) => JSON.parse(String(init?.body)));
  expect(new Set(bodies.map(b => b.editor)).size).toBe(1);
  expect(bodies.every(b => b.revision === 2)).toBe(true);
  expect(privateCalls.every(([, init]) => new Headers(init?.headers).get("x-csrf-token") === "csrf")).toBe(true);
  expect(f.fetch.mock.calls.some(([url]) => String(url).includes("/calls"))).toBe(false);
  f.view.unmount();
  expect(f.operations.at(-1)).toBe("discard");
});

test.each([true, false])("external navigation protects the running test and any unsaved changes (dirty %s)", async dirty => {
  const f = mounted();
  await start();
  if (dirty) { click("Editor"); rename("New name"); }
  await act(async () => { await f.router.navigate(back); });
  expect(screen.getByRole("alertdialog")).toHaveTextContent("Your test call will end");
  expect(screen.getByRole("alertdialog").textContent?.includes("have not been saved")).toBe(dirty);
  click("Keep editing");
  expect(f.released()).toBe(false);
  await act(async () => { await f.router.navigate(back); });
  click("End call and leave");
  await screen.findByText("Flow directory");
  expect(f.released()).toBe(true);
  expect(f.operations.filter(op => op === "leave")).toHaveLength(1);
});

test("pagehide winds down local media immediately, including when the page is cached", async () => {
  const f = mounted();
  await start();
  expect(window.dispatchEvent(new Event("beforeunload", {cancelable: true}))).toBe(false);
  act(() => { window.dispatchEvent(new Event("pagehide")); });
  expect(f.released()).toBe(true);
  expect(f.operations.at(-1)).toBe("leave");
  expect(screen.getByText("No test calls yet")).toBeVisible();
  expect(window.dispatchEvent(new Event("beforeunload", {cancelable: true}))).toBe(true);
});

test("a reader sees an explanation before asking for the microphone or preparing an attempt", async () => {
  const f = mounted(id, false);
  fireEvent.click(await screen.findByRole("button", {name: "Dialer"}));
  expect(screen.getByText(/need edit access/)).toBeVisible();
  expect(screen.getByRole("button", {name: "Start call"})).toBeDisabled();
  expect(f.operations).toEqual([]);
});

test.each([401, 403])("authorization loss in the editor closes a live test immediately (%s)", async status => {
  const f = mounted();
  await start();
  click("Editor");
  rename("My edits");
  f.fetch.mockImplementation(() => reply(status === 403 ? {error: {code: "authoring_forbidden"}} : {}, status));
  saveDraft();
  await waitFor(() => expect(f.released()).toBe(true));
  expect(screen.getByRole("button", {name: "Edit flow name"})).toHaveTextContent("My edits");
  click("Dialer");
  expect(screen.getByRole("button", {name: "Start call"})).toBeDisabled();
  expect(screen.getByText("No test calls yet")).toBeVisible();
});

test("a new flow waits for consent across cancellation and pagehide before saving or requesting media", async () => {
  const f = mounted("new");
  await screen.findByRole("button", {name: "Select Agent"});
  rename("Help desk");
  writeInitialPrompt();
  click("Dialer");
  click("Start call");
  expect(f.operations).toEqual([]);
  click("Cancel");
  expect(dialer().getByRole("heading", {name: "Help desk"})).toBeVisible();
  expect(dialer().getByText("Draft")).toBeVisible();
  click("Start call");
  act(() => {window.dispatchEvent(new Event("pagehide"));});
  expect(screen.queryByRole("alertdialog")).toBeNull();
  expect(f.operations).toEqual([]);
  expect(f.router.state.location.pathname).toBe(back + "/new");
  click("Start call");
  const confirm = screen.getByRole("button", {name: "Save draft & Proceed"});
  fireEvent.click(confirm);
  fireEvent.click(confirm);
  await dialer().findByRole("button", {name: "End call"});
  for (const op of ["save", "prepare", "mic", "start"]) {
    expect(f.operations.filter(action => action === op)).toHaveLength(1);
  }
});

test.each([
  { flow_id: id, revision: 2 },
  { flow_id: id, revision: 4 },
  { flow_id: "another", revision: 3 },
])("a mismatched draft acknowledgement %o preserves edits without preparing a call", async saved => {
  const f = mounted();
  await screen.findByRole("button", {name: "Select Agent"});
  const normal = f.fetch.getMockImplementation()!;
  f.fetch.mockImplementation((input, init) => init?.method === "PUT"
    ? reply({flow: saved}, 201) : normal(input, init));
  rename("Do not lose this edit");
  click("Dialer");
  click("Start call");
  click("Save draft & Proceed");
  await waitFor(() => expect(dialer().queryByText("Saving draft…")).toBeNull());
  expect(f.operations).toEqual([]);
  expect(await dialer().findByRole("alert")).toHaveTextContent("Couldn't save");
  expect(dialer().getByRole("heading", {name: "Do not lose this edit"})).toBeVisible();
  expect(dialer().getByText("Draft")).toBeVisible();
});

test("pagehide withdraws a start that is still saving, even if the cached page resumes", async () => {
  const f = mounted("new");
  await screen.findByRole("button", {name: "Select Agent"});
  writeInitialPrompt();
  const standard = f.fetch.getMockImplementation()!;
  let complete!: (result: Response) => void;
  f.fetch.mockImplementation((input, init) => String(input).endsWith("/flows") && init?.method === "POST"
    ? new Promise(resolve => {complete = resolve;}) : standard(input, init));
  click("Dialer");
  click("Start call");
  click("Save draft & Proceed");
  expect(screen.getByText("Saving draft…")).toBeVisible();
  act(() => {window.dispatchEvent(new Event("pagehide"));});
  await act(async () => complete(await reply({flow: {...stored, flow_id: id}}, 201)));
  await waitFor(() => expect(f.router.state.location.pathname).toBe(back + "/" + id));
  expect(f.operations).toEqual([]);
  expect(screen.getByRole("button", {name: "Start call"})).toBeEnabled();
});

test("a saved guardrail without Decisions blocks the call before opening the microphone", async () => {
  const f = mounted();
  const standard = f.fetch.getMockImplementation()!;
  const source = structuredClone(stored.flow_definition);
  const agent = source.participants.p2!;
  if (agent.type !== "agent") throw new Error("Missing agent fixture");
  agent.name = "Reception";
  agent.guardrails = { before_turn: [{ question: "Can the agent respond?", required_answer: "yes" }] };
  f.fetch.mockImplementation((input, init) => String(input).endsWith("/flows/" + id)
    ? reply({flow: {...stored, flow_id: id, flow_definition: source}}) : standard(input, init));
  fireEvent.click(await screen.findByRole("button", {name: "Dialer"}));
  expect(screen.getByRole("button", {name: "Start call"})).toBeDisabled();
  expect(screen.getByText(/Resolve the errors in Review/)).toBeVisible();
  expect(openBrowserMedia).not.toHaveBeenCalled();
  click("Editor");
  click("1 issue");
  expect(screen.getByText("Decision model is required for Reception")).toBeVisible();
  expect(screen.getByText("Choose a model to evaluate guardrail questions.")).toBeVisible();
  expect(screen.queryByText("p2 requires decisions for guardrails.")).toBeNull();
});

test.each([503, 401])("guardrail ID readback (%s) distinguishes missing IDs from session expiry", async status => {
  const f = mounted();
  const standard = f.fetch.getMockImplementation()!;
  const source = structuredClone(stored.flow_definition);
  const agent = source.participants.p2!;
  if (agent.type !== "agent") throw new Error("Missing agent fixture");
  agent.guardrails = { before_turn: [{ question: "Can the agent respond?", required_answer: "yes" }] };
  // The readback case needs a valid saved draft to reach an active call.
  source.defaults!.capabilities!.decisions = { provider: "jev", model: "jev-1.14.0" };
  let wrote = false;
  f.fetch.mockImplementation((input, init) => {
    if (init?.method === "PUT") {
      wrote = true;
      return reply({flow:{flow_id: id, revision: 3}}, 201);
    }
    if (String(input).endsWith("?revision=3")) return reply({}, status);
    if (!wrote && String(input).endsWith("/flows/" + id)) return reply({flow: {...stored, flow_id: id, flow_definition: source}});
    return standard(input, init);
  });
  await start();
  click("Editor");
  rename("Retain test");
  saveDraft();
  if (status === 401) {
    await waitFor(() => expect(f.released()).toBe(true));
    expect(screen.getByText(/session expired/)).toBeVisible();
    expect(screen.getByRole("button", {name: "Edit flow name"})).toHaveTextContent("Retain test");
    click("Dialer");
    expect(screen.getByText("No test calls yet")).toBeVisible();
    expect(screen.getByRole("button", {name: "Start call"})).toBeDisabled();
    return;
  }
  await screen.findByText(/Reload to get the assigned guardrail/);
  expect(f.released()).toBe(false);
  click("Dialer");
  click("End call");
  await screen.findByRole("button", {name: "Call again"});
  click("Editor");
  click("Dialer");
  expect(screen.getByText("Previous call")).toBeVisible();
  expect(screen.getByRole("button", {name: "Start call"})).toBeDisabled();
  expect(screen.getByRole("alert")).toHaveTextContent("Reload");
  click("Editor");
  click("Reload");
  await waitFor(() => expect(screen.getByRole("button", {name: "Edit flow name"})).toHaveTextContent("Original"));
  click("Dialer");
  expect(screen.getByRole("button", {name: "Start call"})).toBeEnabled();
  expect(screen.getByText("Previous call")).toBeVisible();
});

test.each(["Cancel", "Save draft & Proceed"])("an earlier manual save leaves the call choice open for %s", async choice => {
  const f = mounted("new");
  await screen.findByRole("button", {name: "Select Agent"});
  rename("Help desk");
  writeInitialPrompt();
  const standard = f.fetch.getMockImplementation()!;
  let complete!: (result: Response) => void;
  const save = vi.fn(() => new Promise<Response>(resolve => { complete = resolve; }));
  f.fetch.mockImplementation((input, init) => String(input).endsWith("/flows") && init?.method === "POST"
    ? save() : standard(input, init));

  saveDraft();
  await waitFor(() => expect(save).toHaveBeenCalledOnce());
  click("Dialer");
  click("Start call");
  expect(screen.getByRole("alertdialog")).toBeVisible();

  await act(async () => complete(await reply({flow: {...stored, flow_id: id}}, 201)));
  await waitFor(() => expect(f.router.state.location.pathname).toBe(back + "/" + id));
  expect(f.operations).toEqual([]);
  expect(screen.queryByRole("alertdialog")).toBeVisible();
  click(choice);
  if (choice === "Cancel") {
    expect(f.operations).toEqual([]);
    expect(dialer().getByRole("button", {name: "Start call"})).toBeEnabled();
  } else {
    await dialer().findByRole("button", {name: "End call"});
    expect(f.operations.slice(0, 3)).toEqual(["prepare", "mic", "start"]);
  }
  expect(save).toHaveBeenCalledOnce();
  expect(f.fetch.mock.calls.some(([, init]) => init?.method === "PUT")).toBe(false);
});

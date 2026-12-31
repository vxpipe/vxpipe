import { addParticipantWithDefaults } from "./participants";
import { expect, test, vi } from "vitest";
import { modelCatalogFixture } from "../modelCatalogFixtures";
import { createModelCatalogClient } from "./model-catalog-client";
import { editorFixture } from "./editorFixtures";
import { createEditorApi } from "./editor-api";
import { validateSource } from "./validation";

const reply = (value: unknown, status = 200) => Promise.resolve(new Response(JSON.stringify(value), { status }));
const stored = { flow_id: "hello", revision: 2, latest_revision: 3, published_revision: 1, flow_definition: editorFixture.source };

test("reads immutable source and historical metadata with scoped, abortable requests", async () => {
  const fetch = vi.fn(() => reply({ flow: stored }));
  const api = createEditorApi("tenant / one", "csrf", fetch);
  const signal = new AbortController().signal;
  const snapshot = await api.read("hello", signal, 2);
  expect(snapshot.document.source).toEqual(editorFixture.source);
  expect(snapshot.document.readOnly).toBe(true);
  expect(snapshot.saved).toEqual({ flowId: "hello", revision: 2, publishedRevision: 1 });
  expect(fetch).toHaveBeenCalledWith("/api/tenants/tenant%20%2F%20one/flows/hello?revision=2", expect.objectContaining({ signal, credentials: "same-origin", cache: "no-store" }));
});

test("an explicit revision load rejects a different saved revision", async () => {
  const api = createEditorApi("tenant", "csrf", () => reply({ flow: stored }));
  await expect(api.read("hello", new AbortController().signal, 1)).rejects.toThrow("Invalid saved revision");
});

test("allocates above historical refs without adding a watermark on open", async () => {
  const api = createEditorApi("tenant", "csrf", vi.fn(() => reply({ flow: { ...stored, participant_key_floor: 7 } })));
  const { document } = await api.read("hello", new AbortController().signal);
  expect(document.source).toEqual(editorFixture.source);
  expect(addParticipantWithDefaults(document, "agent").key).toBe("p8");
});

test("create, append and publish use exact bodies and CSRF; failures retain field paths", async () => {
  const fetch = vi.fn(() => reply({ flow: stored }, 201));
  const api = createEditorApi("tenant", "csrf", fetch);
  const signal = new AbortController().signal;
  const request = { id: 1, action: "save" as const, source: editorFixture.source };
  expect(await api.execute(request, signal)).toEqual({ status: 201, flowId: "hello", revision: 2 });
  expect(fetch).toHaveBeenLastCalledWith("/api/tenants/tenant/flows", expect.objectContaining({ method: "POST", headers: expect.objectContaining({ "x-csrf-token": "csrf" }), body: JSON.stringify({ flow_definition: editorFixture.source, prompt_mentions_version: 1 }) }));
  await api.execute({ ...request, flowId: "hello" }, signal);
  expect(fetch).toHaveBeenLastCalledWith(expect.stringContaining("/flows/hello"), expect.objectContaining({ method: "PUT" }));
  await api.execute({ ...request, action: "publish", flowId: "hello", revision: 2 }, signal);
  expect(fetch).toHaveBeenLastCalledWith(expect.stringContaining("/hello/revisions/2/publish"), expect.objectContaining({ method: "POST", body: "{}" }));
  const error = { code: "invalid_flow", path: ["participants", "intake", "prompt"], reason: "required" };
  fetch.mockImplementation(() => reply({ error }, 422));
  expect(await api.execute(request, signal)).toEqual({ status: 422, error });
  fetch.mockImplementation(() => reply({}, 401));
  expect(await api.execute(request, signal)).toEqual({ status: 401 });
  fetch.mockImplementation(() => reply({ flow: { revision: 2 } }, 201));
  await expect(api.execute(request, signal)).rejects.toThrow();
});

test("a rejected publish decodes every draft issue while a save decodes its flow list", async () => {
  const missing = { code: "missing_model_selection", path: ["defaults", "capabilities", "text_to_speech"], reason: "agent requires text_to_speech." };
  const entry = { code: "missing_model_selection", path: ["participants", "__entry__", "opening"], reason: "__entry__ needs an opening voice." };
  const api = createEditorApi("tenant", "csrf", vi.fn(() => reply({ error: { code: "flow_not_publishable", path: missing.path, reason: missing.reason, validation_errors: [missing, entry, { code: 1 }] } }, 409)));
  const signal = new AbortController().signal;
  expect(await api.execute({ id: 1, action: "publish", source: editorFixture.source, flowId: "hello", revision: 2 }, signal)).toEqual({
    status: 409, error: { code: "flow_not_publishable", path: missing.path, reason: missing.reason, validationErrors: [missing, entry] },
  });
  const saved = createEditorApi("tenant", "csrf", vi.fn(() => reply({ flow: { ...stored, revision: 3, validation_errors: [missing, entry] } }, 201)));
  expect(await saved.execute({ id: 1, action: "save", source: editorFixture.source }, signal)).toEqual({ status: 201, flowId: "hello", revision: 3, validationErrors: [missing, entry] });
});

test("loads safe named lookups without live discovery", async () => {
  const fetch = vi.fn(() => reply({ can_edit: true, credential_names: { google: ["primary"] }, telephony_services: [{ key: "phone", name: "phone" }], mcp_integrations: ["help"], mcp_integration_labels: { help: "Help desk" }, tool_catalog: { mcp_available: true, tools: [{ type: "platform", tool: "hangup", description: "End the call." }] } }));
  const api = createEditorApi("tenant", "csrf", fetch);
  const signal = new AbortController().signal;
  expect(await api.lookups(signal)).toEqual({ canEdit: true, asteriskAccounts: [], credentialNames: { google: ["primary"] }, telephonyServices: [{ key: "phone", name: "phone" }], mcpIntegrations: ["help"], toolCatalog: { integrationLabels: { help: "Help desk" }, mcpAvailable: true, tools: [{ type: "platform", tool: "hangup", description: "End the call." }] } });
});

test.each([false, undefined, "true"])("only an explicit grant enables test calls, got %j", async grant => {
  const fetch = vi.fn(() => reply({ can_edit: grant, credential_names: {}, telephony_services: [], mcp_integrations: [],
    tool_catalog: { mcp_available: false, tools: [] } }));
  const api = createEditorApi("tenant", "csrf", fetch);
  expect((await api.lookups(new AbortController().signal)).canEdit).toBe(false);
});

test("a no-op editor save preserves an API-authored integer enum beyond Number precision", async () => {
  const source = {
    ...editorFixture.source,
    call_variables: { sections: { ...editorFixture.source.call_variables?.sections, account: { schema: {
      type: "object", properties: { external_id: { type: "integer", enum: ["EXACT_INTEGER"] } },
    } } } },
  };
  // Use the actual JSON spelling returned by the server, not an already rounded JS number.
  const response = JSON.stringify({ flow: { ...stored, flow_definition: source } })
    .replace('"EXACT_INTEGER"', "9007199254740993");
  const fetch = vi.fn((_input: RequestInfo | URL, init?: RequestInit) =>
    init?.method === "PUT" ? reply({ flow: stored }, 201) : Promise.resolve(new Response(response)));
  const api = createEditorApi("tenant", "csrf", fetch);
  const signal = new AbortController().signal;
  const snapshot = await api.read("hello", signal);
  expect(validateSource(snapshot.document.source)).toEqual([]);
  await api.execute({ id: 1, action: "save", flowId: "hello", source: snapshot.document.source }, signal);

  expect(fetch.mock.calls.at(-1)?.[1]?.body).toContain('"enum":[9007199254740993]');
});

test("phone inventory uses a scoped abortable request with server search, pagination and current-flow exclusion", async () => {
  const fetch = vi.fn(() => reply({ numbers: [{ id: "1", number: "+15550001000", name: "Office", available: false, assigned_to: ["Reception"] }], next_page: "next" }));
  const signal = new AbortController().signal;
  const result = await createEditorApi("tenant", "csrf", fetch).phoneNumbers("office / phone", "555", "page-token", signal, "current");
  expect(result).toEqual({ numbers: [{ id: "1", number: "+15550001000", name: "Office", available: false, assignedTo: ["Reception"] }], nextPage: "next" });
  expect(fetch).toHaveBeenCalledWith("/api/tenants/tenant/telephony-services/office%20%2F%20phone/numbers?search=555&page=page-token&flow_id=current", expect.objectContaining({ signal, credentials: "same-origin", cache: "no-store" }));
});

test("model choices exclude unconfigured or unavailable providers before fetching models", async () => {
  const fetch = vi.fn((input: RequestInfo | URL) => {
    const url = new URL(String(input), "https://console.test");
    const capability = url.searchParams.get("capability");
    if (url.pathname.endsWith("/models")) return reply({ models: modelCatalogFixture.text_to_speech!.elevenlabs });
    return reply({ providers: capability === "text_to_speech" ? [
      { id: "elevenlabs", credential_available: true }, { id: "cartesia", credential_available: false }, { id: "deepgram" },
    ] : [] });
  });
  const client = createModelCatalogClient("tenant", fetch);
  expect(await client.providers("text_to_speech")).toEqual([{id: "elevenlabs"}]);
  expect(await client.models("elevenlabs", "text_to_speech")).toEqual(modelCatalogFixture.text_to_speech!.elevenlabs);
  expect(fetch.mock.calls.filter(([path]) => String(path).includes("/models"))).toHaveLength(1);
});

test("reads and writes publication metadata independently from immutable revision IDs", async () => {
  const publication = { timezone: "Asia/Kolkata", version: 2, revision: 7, unpublished_changes: false, draft_saved_at: "2026-11-17T12:00:00Z",
    history: [{ version: 2, published_at: "2026-11-17T11:00:00Z" }] };
  const fetch = vi.fn(() => reply({ flow: { ...stored, revision: 9, latest_revision: 9, published_revision: 7, publication } }));
  const api = createEditorApi("tenant", "csrf", fetch);
  const signal = new AbortController().signal;
  const snapshot = await api.read("hello", signal);
  expect(snapshot.saved?.publication).toEqual({ timezone: "Asia/Kolkata", version: 2, revision: 7, unpublishedChanges: false, draftSavedAt: "2026-11-17T12:00:00Z",
    history: [{ version: 2, publishedAt: "2026-11-17T11:00:00Z" }] });
  const result = await api.execute({ id: 1, action: "publish", source: snapshot.document.source, flowId: "hello", revision: 9 }, signal);
  expect(result.revision).toBe(9);
  expect(result.publication).toEqual(snapshot.saved?.publication);
});

test("a previous-schema response is rejected on schema_version", async () => {
  const source = { ...editorFixture.source, schema_version: "20261004.01" };
  const api = createEditorApi("tenant", "csrf", () => reply({ flow: { ...stored, latest_revision: stored.revision, flow_definition: source } }));
  const signal = new AbortController().signal;
  await expect(api.read("hello", signal)).rejects.toThrow(/schema version/i);
});

test("viewing a specific revision shows the standard saved revision notice", async () => {
  const source = structuredClone(editorFixture.source);
  const api = createEditorApi("tenant", "csrf", () => reply({ flow: { ...stored, flow_definition: source } }));
  const snapshot = await api.read("hello", new AbortController().signal, stored.revision);
  expect(snapshot.document.notice).toBe("Viewing revision 2. This saved revision is read-only.");
});

test("save returns assigned question IDs from the exact written revision", async () => {
  const { setGuardrailQuestions } = await import("./guardrails");
  const q = { question: "In scope?", required_answer: "yes" as const };
  const draft = setGuardrailQuestions(editorFixture, "intake", "before_turn", [q]);
  const written = setGuardrailQuestions(draft, "intake", "before_turn", [{ ...q, id: "q_saved" }]);
  const api = createEditorApi("tenant", "csrf", () => reply({ flow: { ...stored, flow_definition: written.source } }, 201));
  const result = await api.execute({ id: 1, action: "save", source: draft.source }, new AbortController().signal);
  expect(result.savedSource).toEqual(written.source);
});

test("a question ID from a different revision cannot unlock a saved draft", async () => {
  const { setGuardrailQuestions } = await import("./guardrails");
  const question = { question: "In scope?", required_answer: "yes" as const };
  const draft = setGuardrailQuestions(editorFixture, "intake", "before_turn", [question]);
  const other = setGuardrailQuestions(draft, "intake", "before_turn", [{ ...question, id: "q_other" }]);
  const api = createEditorApi("tenant", "csrf", (_, options) => options?.method === "PUT"
    ? reply({ flow: { flow_id: "hello", revision: 3 } }, 201)
    : reply({ flow: { ...stored, revision: 2, flow_definition: other.source } }));
  const result = await api.execute({ id: 1, action: "save", flowId: "hello", revision: 2, source: draft.source },
    new AbortController().signal);
  expect(result).toMatchObject({ status: 201, flowId: "hello", revision: 3, questionIdsUnavailable: true });
  expect(result.savedSource).toBeUndefined();
});

test.each([1, 2, 4])("saving revision 2 cannot acknowledge revision %i", async revision => {
  const api = createEditorApi("tenant", "csrf", () => reply({ flow: { flow_id: "hello", revision } }, 201));
  await expect(api.execute({ id: 1, action: "save", flowId: "hello", revision: 2, source: editorFixture.source },
    new AbortController().signal)).rejects.toThrow("Invalid saved revision");
});

test("keeps the committed revision when its returned source lost an unassigned question", async () => {
  const { setGuardrailQuestions } = await import("./guardrails");
  const draft = setGuardrailQuestions(editorFixture, "intake", "before_turn", [{ question: "In scope?", required_answer: "yes" }]);
  const api = createEditorApi("tenant", "csrf", () => reply({ flow: stored }, 201));
  expect(await api.execute({ id: 1, action: "save", source: draft.source }, new AbortController().signal)).toMatchObject({ status: 201, flowId: "hello", revision: 2, questionIdsUnavailable: true });
});

test("a revision fetch decodes persisted draft issues on read", async () => {
  const first = { code: "missing_model_selection", path: ["defaults", "capabilities", "text_to_speech"], reason: "intake requires text_to_speech for agent replies." };
  const second = { code: "missing_model_selection", path: ["defaults", "capabilities", "decisions"], reason: "Choose a Decisions model for guardrails before publishing." };
  const api = createEditorApi("tenant", "csrf", () => reply({ flow: { ...stored, validation_errors: [first, second, { code: 1 }] } }));
  const snapshot = await api.read("hello", new AbortController().signal);
  expect(snapshot.validationErrors).toEqual([first, second]);
});

test("reads a literal __proto__ participant and its missing summary with exact integer source", async () => {
  const participant = { ...editorFixture.source.participants.intake, exact_integer: "EXACT_INTEGER" };
  const source = { ...editorFixture.source, participants: { ["__proto__"]: participant } };
  const response = JSON.stringify({ flow: { ...stored, flow_definition: source, voice_summaries: {
    defaults: {}, participants: { ["__proto__"]: { text_to_speech: null } },
  } } }).replaceAll('"__proto__"', '"__pr\\u006fto__"').replace('"EXACT_INTEGER"', "9007199254740993");

  const api = createEditorApi("tenant", "csrf", vi.fn(async () => new Response(response)));
  const snapshot = await api.read("hello", new AbortController().signal);
  expect(Object.hasOwn(snapshot.document.source.participants, "__proto__")).toBe(true);
  expect(snapshot.document.source.participants.__proto__).toMatchObject({ exact_integer: 9007199254740993n });
  expect(snapshot.voiceSummaries).toEqual({ '["__proto__","text_to_speech"]': null });
});

test("keeps a creation ID on browser create requests only", async () => {
  const fetch = vi.fn(() => reply({ flow: stored }, 201));
  const api = createEditorApi("tenant", "csrf", fetch);
  const signal = new AbortController().signal;
  const request = { id: 1, creationId: crypto.randomUUID(), action: "save" as const, source: editorFixture.source };
  // An idempotent create can return an existing revision without a base.
  const created = await api.execute(request, signal);
  expect(created).toMatchObject({ status: 201, flowId: "hello", revision: 2 });
  expect(await api.execute(request, signal)).toEqual(created);
  expect(fetch).toHaveBeenCalledWith("/api/tenants/tenant/flows", expect.objectContaining({
    headers: expect.objectContaining({"x-vxpipe-creation-id": request.creationId}),
  }));
  await api.execute({ ...request, flowId: "42", revision: 1 }, signal);
  expect(fetch).toHaveBeenLastCalledWith("/api/tenants/tenant/flows/42", expect.objectContaining({
    headers: expect.not.objectContaining({"x-vxpipe-creation-id": expect.anything()}),
  }));
});

test("a reopened draft includes recording warnings independently of validation errors", async () => {
  const warning = { code: "recording_unavailable", path: ["media_policy", "record_audio"], reason: "This installation cannot record." };
  const api = createEditorApi("tenant", "csrf", vi.fn(() => reply({ flow: { ...stored, validation_warnings: [warning] } })));
  expect(await api.read("hello", new AbortController().signal)).toMatchObject({ validationWarnings: [warning] });
});

test("accepts independent pricing rows and ignores malformed data without blocking editor lookups", async () => {
  const rate = { input_per_million_tokens: 0, output_per_million_tokens: 0.1 };
  const valid = { "org/model": { llm: rate } };
  const lookups = async (model_prices: unknown) => {
    const fetch = vi.fn(() => reply({ can_edit: true, credential_names: {}, telephony_services: [], mcp_integrations: [],
      tool_catalog: { mcp_available: false, tools: [] }, model_prices }));
    return createEditorApi("tenant", "csrf", fetch).lookups(new AbortController().signal);
  };
  const snapshot = { schema_version: 1, currency: "USD", providers: {
    broken: null, google: { models: { ...valid, invalid: { llm: { input_per_million_tokens: "3" } } } },
  } };
  const loaded = await lookups(snapshot);
  expect(loaded.prices?.providers).toEqual({ google: { models: valid } });
  for (const data of [null, [], { ...snapshot, currency: "EUR" }, { ...snapshot, schema_version: 2 }]) {
    const result = await lookups(data);
    expect(result.canEdit).toBe(true);
    expect(result.prices).toBeUndefined();
  }
});

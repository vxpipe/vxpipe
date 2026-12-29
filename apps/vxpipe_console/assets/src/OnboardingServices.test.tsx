import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { modelCatalogFixture } from "./admin/modelCatalogFixtures";
import { App } from "./App";

const tenant = { key: "AAAAAAAAAAAAAAAA", name: "Acme", created_at: "2026-09-19T01:00:00Z" };
const tenantApi = `/api/tenants/${tenant.key}`;
const platformApi = "/api/platform/services";
const directory = {
  model_catalog: modelCatalogFixture,
  provider_capabilities: {
    deepgram: ["credential", "stt", "tts"],
    google: ["credential", "llm"],
    jev: ["credential", "decisions"],
    twilio: ["credential", "telephony"],
  },
};
const binding = (provider: string, source: "tenant" | "platform", inherited = false) => ({
  provider, name: provider, source, status: "connected", credential_id: inherited ? null : `${provider}-id`,
  platform_available: source === "platform", saved_fields: [], last_validated_at: null,
});
const selectTab = (name: string) => fireEvent.mouseDown(screen.getByRole("tab", { name }), { button: 0 });

function setup(fetchServices: typeof fetch, permissions: string[]) {
  window.history.replaceState({}, "", `/t/${tenant.key}/getting-started`);
  const grants = ["tenants.write", "tenant_services.read", ...permissions].map(permission => ({
    permission, scope: permission.startsWith("tenant_") ? "all_tenants" : "installation",
  }));
  const fetchImpl = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    if (input === "/admin/api/session") return Response.json({
      user: { id: "operator", email: "operator@example.test", enabled: true, roleId: "role", memberships: [] },
      role: { id: "role", name: "Operator", kind: null, grants },
    });
    if (String(input).startsWith("/admin/api/navigation?")) {
      const none = { read: false, write: false };
      return Response.json({
        actor: { id: "operator", kind: "member" }, tenant_scope: "all", directory_access: true,
        landing_path: "/tenants", directory_path: "/tenants", platform_destinations: [],
        tenant: { ...tenant, can_edit: true, dashboard_path: `/t/${tenant.key}/dashboard`, capabilities: {
          calls: none, flows: none, services: { read: true, write: false },
          api_keys: { read: true, write: permissions.includes("tenant_api_keys.write") },
        } },
      });
    }
    if (input === `/api/onboarding/tenants/${tenant.key}`) return Response.json({ tenant });
    return fetchServices(input, init);
  });
  const onSessionExpired = vi.fn();
  render(<App csrfToken="csrf" fetchImpl={fetchImpl} onSessionExpired={onSessionExpired} />);
  return { fetchImpl, onSessionExpired };
}

afterEach(() => {
  cleanup();
  window.history.replaceState({}, "", "/");
});

test("a platform writer adds a shared service without tenant write access and refreshes effective coverage", async () => {
  let saved = false;
  const { fetchImpl } = setup(async (url, init) => {
    if (url === `${tenantApi}/service-bindings`) return Response.json({
      ...directory, tenant, bindings: [
        binding("google", "tenant"), binding("jev", "platform", true),
        ...(saved ? [binding("deepgram", "platform", true)] : []),
      ],
    });
    if (url === platformApi || url === `${platformApi}/deepgram/deepgram`) return Response.json({
      ...directory, tenant: null, bindings: saved ? [binding("deepgram", "platform")] : [],
    });
    if (url === "/api/platform/credentials" && init?.method === "POST") {
      saved = true;
      return Response.json({}, { status: 201 });
    }
    return new Response(null, { status: 404 });
  }, ["platform_services.read", "platform_services.write"]);
  const checklist = await screen.findByRole("complementary", { name: "Capabilities" });
  expect(checklist).toHaveTextContent("Decision modelsCovered");
  expect(checklist).toHaveTextContent("Speech-to-textMissing");
  expect(screen.getByRole("tab", { name: "This tenant", selected: true })).toBeVisible();
  expect(screen.getByRole("button", { name: "Review Google AI Studio" })).toBeDisabled();
  expect(screen.queryByRole("button", { name: /^Add / })).toBeNull();
  expect(fetchImpl.mock.calls.some(([url]) => url === platformApi)).toBe(false);

  selectTab("Platform");
  fireEvent.click(await screen.findByRole("button", { name: "Add Deepgram" }));
  fireEvent.change(await screen.findByLabelText("API key"), { target: { value: "example" } });
  const dialog = within(screen.getByRole("dialog"));
  expect(dialog.getByText("Platform connection")).toBeVisible();
  fireEvent.click(dialog.getByRole("button", { name: "Save" }));
  expect(await screen.findByRole("button", { name: "Review Deepgram" })).toBeEnabled();
  expect(fetchImpl).toHaveBeenCalledWith("/api/platform/credentials", expect.objectContaining({
    method: "POST", headers: expect.objectContaining({ "x-csrf-token": "csrf" }),
  }));
  expect(screen.getByRole("tab", { name: "Platform", selected: true })).toBeVisible();
  await waitFor(() => expect(screen.getByRole("group", { name: "Platform services" })).toHaveFocus());
  await waitFor(() => expect(checklist).toHaveTextContent("Speech-to-textCovered"));
  expect(screen.getByLabelText("Setup progress")).toHaveTextContent("ServicesConnected");
  selectTab("This tenant");
  expect(screen.queryByRole("button", { name: "Review Deepgram" })).toBeNull();
  expect(checklist).not.toHaveTextContent(/Deepgram|TypeSafe|Platform/);
});

test("tenant editors can override a shared service without platform controls or platform requests", async () => {
  let saved = false;
  const { fetchImpl } = setup(async (url, init) => {
    if (url === `${tenantApi}/credentials` && init?.method === "POST") {
      saved = true;
      return Response.json({}, { status: 201 });
    }
    return Response.json({
      ...directory, tenant, bindings: [
        saved ? binding("google", "tenant") : binding("google", "platform", true),
        binding("twilio", "platform", true),
      ],
    });
  }, ["tenant_api_keys.write", "platform_services.read"]);
  const checklist = await screen.findByRole("complementary", { name: "Capabilities" });
  expect(checklist).toHaveTextContent("TelephonyCovered");
  expect(screen.queryByRole("tablist")).toBeNull();
  fireEvent.click(screen.getByRole("button", { name: "Add Google AI Studio" }));
  fireEvent.change(await screen.findByLabelText("API key"), { target: { value: "example" } });
  const dialog = screen.getByRole("dialog");
  expect(dialog).toHaveTextContent("Acme tenant");
  expect(within(dialog).queryByRole("button", { name: "Manage platform services" })).toBeNull();
  fireEvent.click(within(dialog).getByRole("button", { name: "Save" }));
  expect(await screen.findByRole("button", { name: "Review Google AI Studio" })).toBeEnabled();
  await waitFor(() => expect(screen.getByRole("group", { name: "Tenant services" })).toHaveFocus());
  expect(fetchImpl).toHaveBeenCalledWith(`${tenantApi}/credentials`, expect.objectContaining({ method: "POST" }));
  expect(fetchImpl.mock.calls.some(([url]) => String(url).startsWith("/api/platform/"))).toBe(false);
});

test("an unavailable platform list leaves tenant setup usable and can be retried", async () => {
  let unavailable = true;
  setup(async url => {
    if (url === platformApi && unavailable) return new Response(null, { status: 503 });
    return Response.json({ ...directory, tenant: url === platformApi ? null : tenant, bindings: [] });
  }, ["tenant_api_keys.write", "platform_services.read", "platform_services.write"]);
  await screen.findByRole("tab", { name: "Platform" });
  selectTab("Platform");
  expect(await screen.findByRole("alert")).toHaveTextContent("Could not load platform services");
  expect(screen.queryByRole("button", { name: "Add Deepgram" })).toBeNull();
  selectTab("This tenant");
  expect(screen.getByRole("button", { name: "Add Deepgram" })).toBeEnabled();
  selectTab("Platform");
  const retry = await screen.findByRole("button", { name: "Retry" });
  unavailable = false;
  fireEvent.click(retry);
  expect(await screen.findByRole("button", { name: "Add Deepgram" })).toBeEnabled();
});

test("leaving the platform tab cancels its request and ignores a late session failure", async () => {
  let finish!: (response: Response) => void;
  const pending = new Promise<Response>(resolve => { finish = resolve; });
  let signal: AbortSignal | undefined;
  const { onSessionExpired } = setup(async (url, init) => {
    if (url !== platformApi) return Response.json({ ...directory, tenant, bindings: [] });
    if (signal) return new Response(null, { status: 401 });
    signal = init?.signal ?? undefined;
    return pending;
  }, ["platform_services.read", "platform_services.write"]);
  await screen.findByRole("tab", { name: "Platform" });
  selectTab("Platform");
  expect(await screen.findByRole("status", { name: "Loading platform services" })).toBeVisible();
  selectTab("This tenant");
  expect(signal?.aborted).toBe(true);
  await act(async () => finish(new Response(null, { status: 401 })));
  expect(onSessionExpired).not.toHaveBeenCalled();
  selectTab("Platform");
  await waitFor(() => expect(onSessionExpired).toHaveBeenCalledOnce());
});

test("the selected inventory cannot supply a missing effective model or mask an invalid override", async () => {
  setup(async url => url === platformApi
    ? Response.json({ ...directory, tenant: null, bindings: [binding("google", "platform"), binding("jev", "platform")] })
    : Response.json({
      ...directory, tenant, model_catalog: { ...modelCatalogFixture, decisions: {} },
      bindings: [
        { ...binding("google", "tenant"), status: "invalid", platform_available: true },
        binding("jev", "platform", true), binding("deepgram", "tenant"),
      ],
    }), ["platform_services.read", "platform_services.write"]);
  const checklist = await screen.findByRole("complementary", { name: "Capabilities" });
  expect(screen.getByText("Needs attention")).toBeVisible();
  selectTab("Platform");
  expect(await screen.findByRole("button", { name: "Review Google AI Studio" })).toBeEnabled();
  expect(checklist).toHaveTextContent("Decision modelsMissing");
  expect(checklist).toHaveTextContent("Language modelMissing");
  expect(checklist).toHaveTextContent("Text-to-speechCovered");
  expect(screen.getByLabelText("Setup progress")).not.toHaveTextContent("ServicesConnected");
});

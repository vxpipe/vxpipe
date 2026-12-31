import { fireEvent, screen } from "@testing-library/react";
import { vi } from "vitest";
import { modelCatalogFixture } from "../admin/modelCatalogFixtures";
import type { CatalogCapability } from "../admin/modelCatalog";
import { newFlow } from "../admin/flowEditor/seed";

export const source = { ...newFlow(modelCatalogFixture, { direction: "incoming" }).source, name: "Original" };
if (source.participants.p2?.type === "agent") source.participants.p2.prompt = "Handle appointment requests. Ask for the preferred date and time, confirm the caller’s details, and explain the next step clearly.";
export const stored = { flow_id: "1c94f0f7-05d5-4919-a7d5-01d7250e4caf", revision: 2, latest_revision: 2, published_revision: 1, flow_definition: source };
export const reply = (body: unknown, status = 200) => Promise.resolve(new Response(JSON.stringify(body), { status }));
export function transport(canEdit = true) {
  let latest = stored.revision;
  const revisions = new Map([[stored.published_revision, source], [stored.revision, source]]);
  return vi.fn((input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const url = new URL(String(input), "https://console.test");
    if (url.pathname === "/admin/api/session") return reply({
      user: { id: "owner", email: "owner@example.test", roleId: "admin", enabled: true, memberships: [] },
      role: { id: "admin", name: "Admin", description: "", kind: "admin", grants: [] },
    });
    if (url.pathname.endsWith("/flow-editor-lookups")) return reply({ can_edit: canEdit, credential_names: {}, telephony_services: [], mcp_integrations: [], tool_catalog: { tools: [], mcp_available: true } });
    if (url.pathname.includes("/providers")) {
      const models = modelCatalogFixture[url.searchParams.get("capability") as CatalogCapability] ?? {};
      return url.pathname.endsWith("/models") ? reply({ models: models[url.pathname.split("/").at(-2)!] }) : reply({ providers: Object.keys(models).map((id) => ({ id, credential_available: true })) });
    }
    if (url.pathname.endsWith("/voice-summaries")) return reply({ summaries: {} });
    if (init?.method === "POST") return reply({ flow: stored }, 201);
    if (url.pathname.endsWith("/" + stored.flow_id)) {
      if (init?.method === "PUT") {
        const { base_revision, flow_definition } = JSON.parse(String(init.body));
        if (base_revision !== undefined && base_revision !== latest) {
          return reply({ error: { code: "revision_conflict" } }, 409);
        }
        latest += 1;
        revisions.set(latest, flow_definition);
        return reply({ flow: { flow_id: stored.flow_id, revision: latest } }, 201);
      }
      const revision = Number(url.searchParams.get("revision") ?? latest);
      const definition = revisions.get(revision);
      if (!definition) return reply({}, 404);
      return reply({ flow: { ...stored, revision, latest_revision: latest, flow_definition: definition } });
    }
    if (url.pathname.endsWith("/flows")) return reply({ tenant: { key: "AAAAAAAAAAAAAAAA", name: "Demo" }, flows: [], pagination: { page: 1, page_size: 25, total: 0, total_pages: 0 } });
    return reply({}, 404);
  });
}
export const saveDraft = () => {
  fireEvent.keyDown(screen.getByRole("button", { name: "More actions" }), { key: "ArrowDown" });
  fireEvent.click(screen.getByRole("menuitem", { name: "Save as draft" }));
};
export const rename = (value: string) => {
  fireEvent.click(screen.getByRole("button", { name: "Edit flow name" }));
  fireEvent.change(screen.getByRole("textbox", { name: "Flow name" }), { target: { value } });
  fireEvent.click(screen.getByRole("button", { name: "Save name" }));
};
export const writeInitialPrompt = () => {
  fireEvent.click(screen.getByRole("button", { name: "Select Agent" }));
  fireEvent.change(screen.getByRole("textbox", { name: "Prompt" }), { target: { value: "Handle appointment requests. Ask for the preferred date and time, confirm the caller’s details, and explain the next step clearly." } });
};

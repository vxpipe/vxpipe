import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { AuthenticationApi } from "./authenticationApi";
import { ConnectedClients } from "./ConnectedClients";
import { ConnectedClientsView } from "./ConnectedClientsView";

afterEach(cleanup);
const connection = { public_id: "grant-1", client_name: "Research client", resource: "https://vxpipe.test/mcp", inserted_at: "2026-10-16T00:00:00Z", expires_at: "2026-11-15T00:00:00Z" };

test("loads current connections and removes only successfully revoked access", async () => {
  const fetch = vi.fn().mockResolvedValueOnce(Response.json({ connections: [connection] })).mockResolvedValueOnce(new Response(null, { status: 204 }));
  render(<ConnectedClients api={new AuthenticationApi("csrf", fetch)} />);
  expect(await screen.findByText("Research client")).toBeTruthy();
  fireEvent.click(screen.getByRole("button", { name: "Revoke access for Research client" }));
  const dialog = screen.getByRole("dialog", { name: "Revoke access to Research client?" });
  expect(fetch).toHaveBeenCalledTimes(1);
  fireEvent.click(within(dialog).getByRole("button", { name: "Revoke access" }));
  await waitFor(() => expect(screen.queryByText("Research client")).toBeNull());
  expect(screen.getByText("No connected clients.")).toBeTruthy();
  expect(screen.getByRole("status")).toHaveTextContent("Access revoked for Research client");
  expect(fetch).toHaveBeenLastCalledWith("/api/account/connections/grant-1", expect.objectContaining({ method: "DELETE", credentials: "same-origin", headers: expect.objectContaining({ "x-csrf-token": "csrf" }) }));
});

test("failed revocation leaves the connection visible and reports an actionable error", async () => {
  const fetch = vi.fn().mockResolvedValueOnce(Response.json({ connections: [connection] })).mockResolvedValueOnce(Response.json({ error: { code: "unavailable" } }, { status: 503 }));
  render(<ConnectedClients api={new AuthenticationApi("csrf", fetch)} />);
  fireEvent.click(await screen.findByRole("button", { name: "Revoke access for Research client" }));
  fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Revoke access" }));
  expect(await screen.findByRole("alert")).toHaveTextContent("Try again");
  expect(screen.getByRole("dialog")).toBeVisible();
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
  expect(screen.getByText("Research client")).toBeTruthy();
});

test("failed listing can be retried without hiding account details", async () => {
  const fetch = vi.fn().mockRejectedValueOnce(new Error("offline")).mockResolvedValueOnce(Response.json({ connections: [] }));
  render(<ConnectedClients api={new AuthenticationApi("csrf", fetch)} />);
  fireEvent.click(await screen.findByRole("button", { name: "Retry" }));
  expect(await screen.findByText("No connected clients.")).toBeTruthy();
});


test("cancelling revocation leaves access unchanged without sending a delete", async () => {
  const fetch = vi.fn().mockResolvedValue(Response.json({ connections: [connection] }));
  render(<ConnectedClients api={new AuthenticationApi("csrf", fetch)} />);
  const trigger = await screen.findByRole("button", { name: "Revoke access for Research client" });
  trigger.focus();
  fireEvent.click(trigger);
  expect(screen.getByRole("button", { name: "Cancel" })).toHaveFocus();
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  expect(trigger).toHaveFocus();
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(screen.getByText("Research client")).toBeVisible();
});

test("Escape cancels before confirmation and pending revocation submits once", async () => {
  let finish!: (response: Response) => void;
  const deletion = new Promise<Response>((resolve) => { finish = resolve; });
  const fetch = vi.fn().mockResolvedValueOnce(Response.json({ connections: [connection] })).mockReturnValueOnce(deletion);
  render(<ConnectedClients api={new AuthenticationApi("csrf", fetch)} />);
  const trigger = await screen.findByRole("button", { name: "Revoke access for Research client" });
  trigger.focus();
  fireEvent.click(trigger);
  fireEvent.keyDown(screen.getByRole("dialog"), { key: "Escape" });
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  expect(trigger).toHaveFocus();
  expect(fetch).toHaveBeenCalledTimes(1);
  fireEvent.click(trigger);
  const confirm = within(screen.getByRole("dialog")).getByRole("button", { name: "Revoke access" });
  fireEvent.click(confirm);
  fireEvent.click(confirm);
  expect(confirm).toBeDisabled();
  expect(fetch).toHaveBeenCalledTimes(2);
  fireEvent.keyDown(screen.getByRole("dialog"), { key: "Escape" });
  expect(screen.getByRole("dialog")).toBeVisible();
  await act(async () => { finish(new Response(null, { status: 204 })); });
  expect(screen.getByRole("status")).toHaveFocus();
  expect(screen.getByText("No connected clients.")).toBeVisible();
});

test("the connections region is busy only while the list loads", async () => {
  const fetch = vi.fn().mockResolvedValueOnce(Response.json({ connections: [] }));
  render(<ConnectedClients api={new AuthenticationApi("csrf", fetch)} />);
  const region = screen.getByRole("region", { name: "Connected clients" });
  expect(region).toHaveAttribute("aria-busy", "true");
  expect(await screen.findByText("No connected clients.")).toBeVisible();
  expect(region).not.toHaveAttribute("aria-busy", "true");
});

test("Platform MCP opens setup with the installation URL and separates the account's clients", () => {
  const endpoint = "https://gateway.example.test/custom/mcp";
  render(<ConnectedClientsView headingLevel={1} mcpEndpoint={endpoint} connections={[connection]}
    onRetry={vi.fn()} onRevoke={vi.fn()} />);
  expect(screen.getByRole("heading", { name: "Platform MCP", level: 1 })).toBeVisible();
  expect(screen.getByRole("tab", { name: "Setup", selected: true })).toBeVisible();
  expect(screen.queryByText(connection.client_name)).not.toBeInTheDocument();
  expect(screen.getByRole("tab", { name: "Codex", selected: true })).toBeVisible();
  const codex = within(screen.getByRole("tabpanel", { name: "Codex" }));
  expect(codex.getByText(`codex mcp add vxpipe --url ${endpoint}`)).toBeVisible();
  expect(codex.getByRole("button", { name: "Copy Codex setup command" })).toBeVisible();
  expect(codex.getByRole("button", { name: "Copy Codex sign-in command" })).toBeVisible();
  expect(screen.queryByRole("button", { name: "Copy example prompt" })).not.toBeInTheDocument();
  expect(screen.getByText("Install this skill to help your agent use the VxPipe Platform MCP to create and edit flows.")).toBeVisible();
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Others" }));
  expect(screen.getByText(endpoint)).toBeVisible();
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Connections" }));
  expect(screen.getByRole("tabpanel", { name: "Connections" })).toHaveTextContent(
    "MCP clients such as coding agents can use Platform MCP to act on your behalf. Revoke access to prevent further requests from a client.",
  );
  expect(screen.getByRole("button", { name: "Revoke access for Research client" })).toBeEnabled();
});

test("connections stay accessible when the installation has no MCP endpoint", () => {
  render(<ConnectedClientsView headingLevel={1} connections={[connection]} onRetry={vi.fn()} onRevoke={vi.fn()} />);
  expect(screen.getByRole("tab", { name: "Connections", selected: true })).toBeVisible();
  expect(screen.getByText(connection.client_name)).toBeVisible();
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Setup" }));
  expect(screen.getByText("Platform MCP setup is unavailable on this installation.")).toBeVisible();
  expect(screen.queryByRole("button", { name: "Copy MCP URL" })).not.toBeInTheDocument();
});

test("an older grant never supplies the setup URL when the installation has disabled MCP", async () => {
  const fetch = vi.fn().mockResolvedValue(Response.json({ connections: [connection], mcp_endpoint: null }));
  render(<ConnectedClients headingLevel={1} api={new AuthenticationApi("csrf", fetch)} />);
  expect(screen.getByRole("status")).toHaveTextContent("Loading Platform MCP");
  expect(await screen.findByText("Research client")).toBeVisible();
  expect(screen.getByRole("tab", { name: "Connections", selected: true })).toBeVisible();
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Setup" }));
  expect(screen.getByText("Platform MCP setup is unavailable on this installation.")).toBeVisible();
  expect(screen.queryByText(connection.resource)).not.toBeInTheDocument();
});

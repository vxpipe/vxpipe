import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, expect, test } from "vitest";
import { NavigationJourney } from "./NavigationJourney";
import { tenants } from "../authentication/fixtures";

afterEach(cleanup);

const namedSetup = `/t/${tenants[0].key}/getting-started`;

test("pending platform setup keeps the effective checklist and tenant tab usable", async () => {
  render(<NavigationJourney initialPath={namedSetup} state="loading"
    initialSetup={[{ provider: "deepgram", tenantKey: tenants[0].key }]} />);
  await act(async () => { fireEvent.mouseDown(screen.getByRole("tab", { name: "Platform" }), { button: 0 }); });
  expect(screen.getByRole("status", { name: "Loading platform services" })).toHaveAttribute("aria-busy", "true");
  expect(screen.getByRole("complementary", { name: "Capabilities" })).toHaveTextContent("Speech-to-textCovered");
  fireEvent.mouseDown(screen.getByRole("tab", { name: "This tenant" }), { button: 0 });
  expect(screen.getByRole("button", { name: "Review Deepgram" })).toBeVisible();
});

test("the unavailable platform preview retries without leaving setup", async () => {
  render(<NavigationJourney initialPath={namedSetup} state="unavailable" />);
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Platform" }), { button: 0 });
  fireEvent.click(await screen.findByRole("button", { name: "Retry" }));
  expect(await screen.findByRole("button", { name: "Add Deepgram" })).toBeEnabled();
  expect(screen.getByRole("tab", { name: "Platform", selected: true })).toBeVisible();
});

test("platform writers add shared services without changing the tenant's own connections", async () => {
  render(<NavigationJourney initialPath={namedSetup} />);
  const tenant = screen.getByRole("tab", { name: "This tenant", selected: true });
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Platform" }), { button: 0 });
  await openConnection("Add Deepgram");
  expect(await screen.findByText("Platform connection")).toBeVisible();
  fireEvent.change(screen.getByLabelText("API key"), { target: { value: "fixture" } });
  await saveConnection();
  expect(screen.getByRole("button", { name: "Review Deepgram" })).toBeVisible();
  fireEvent.mouseDown(tenant, { button: 0 });
  expect(screen.getByRole("button", { name: "Add Deepgram" })).toBeVisible();
  const checklist = screen.getByRole("complementary", { name: "Capabilities" });
  expect(checklist).toHaveTextContent("Checklist to help preview capabilities provided by services connected.");
  expect(checklist).not.toHaveTextContent(/Deepgram|Platform|Tenant/);
  expect(screen.queryByText(/Using .* from the platform/)).toBeNull();
  expect(screen.queryByText("No services connected yet.")).toBeNull();
  expect(within(checklist).getByText("Speech-to-text").closest("li")).toHaveTextContent("Covered");
  expect(within(checklist).getByText("Text-to-speech").closest("li")).toHaveTextContent("Covered");
  expect(within(checklist).getByText("Language model").closest("li")).toHaveTextContent("Missing");
});

test("platform read permission leaves a tenant editor with only tenant actions", async () => {
  render(<NavigationJourney persona="multiple" initialPath={namedSetup}
    initialSetup={[{ provider: "google" }, { provider: "google", tenantKey: tenants[0].key, status: "invalid" }]} />);
  expect(screen.queryByRole("tablist")).toBeNull();
  expect(screen.getByRole("button", { name: "Add Deepgram" })).toBeEnabled();
  expect(screen.getByRole("button", { name: "Review Google AI Studio" })).toHaveTextContent("Needs attention");
  expect(within(screen.getByRole("complementary", { name: "Capabilities" })).getByText("Speech-to-speech").closest("li")).toHaveTextContent("Missing");
  expect(screen.queryByText(/Voice services ready/)).toBeNull();
});

test("a read-only tenant can see speech-to-speech readiness independently of optional services", () => {
  render(<NavigationJourney persona="service-reader" initialPath={namedSetup}
    initialSetup={[{ provider: "elevenlabs" }, { provider: "jev" }, { provider: "twilio" }]} />);
  expect(screen.queryByRole("tablist")).toBeNull();
  expect(screen.queryByRole("button", { name: /^Add / })).toBeNull();
  expect(screen.getByRole("list", { name: "Setup progress" })).toHaveTextContent("ServicesConnected");
  expect(screen.queryByText(/Voice services ready/)).toBeNull();
  expect(screen.getByRole("complementary", { name: "Capabilities" })).not.toHaveTextContent(/ElevenLabs|TypeSafe|Twilio/);
  expect(screen.queryByText(/Using .* from the platform/)).toBeNull();
  expect(screen.getByText("Language model").closest("li")).toHaveTextContent("Missing");
  expect(screen.getByText("Decision models").closest("li")).toHaveTextContent("Covered");
  expect(screen.getByText("Telephony").closest("li")).toHaveTextContent("Covered");
});

async function openConnection(name: string) {
  const button = await screen.findByRole("button", { name });
  await act(async () => { fireEvent.click(button); });
}

async function saveConnection() {
  const dialog = screen.getByRole("dialog");
  const save = within(dialog).getByRole("button", { name: "Save" });
  await act(async () => { fireEvent.click(save); });
  await waitFor(() => expect(dialog).not.toBeInTheDocument());
}

test("getting started opens saved settings through the production credential controls", async () => {
  render(<NavigationJourney initialPath="/getting-started" />);
  await openConnection("Add Deepgram");
  fireEvent.change(await screen.findByLabelText("API key"), { target: { value: "fixture" } });
  await saveConnection();
  await openConnection("Review Deepgram");
  expect(await screen.findByRole("button", { name: "Edit" })).toBeVisible();
  expect(screen.queryByDisplayValue("fixture")).toBeNull();
});

test("getting started loads Telnyx settings using the same scoped application dialog", async () => {
  render(<NavigationJourney initialPath="/getting-started" />);
  await openConnection("Add Telnyx");
  expect(await screen.findByRole("tab", { name: "SIP credentials" })).toBeVisible();
});

test("tenant Telnyx application ID survives saving and reviewing onboarding credentials", async () => {
  render(<NavigationJourney initialPath="/getting-started" />);
  await openConnection("Add Telnyx");
  for (const [label, value] of [["Voice API application ID", "demo-app"], ["API key", "fixture"], ["Public key", "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="]]) {
    fireEvent.change(await screen.findByLabelText(label), { target: { value } });
  }
  await saveConnection();
  await openConnection("Review Telnyx");
  expect(await screen.findByDisplayValue("demo-app")).toBeVisible();
});

test("Platform MCP setup explains authoring and keeps the dashboard accessible", async () => {
  render(<NavigationJourney initialPath="/getting-started" />);
  const setup = await screen.findByRole("button", { name: "Continue to MCP (optional)" });
  expect(screen.queryByRole("tablist", { name: "Coding agent" })).toBeNull();
  expect(screen.queryByRole("button", { name: "Go to dashboard" })).toBeNull();
  fireEvent.click(setup);
  expect(screen.queryByRole("heading", { name: "Connect your services" })).toBeNull();
  expect(screen.getByRole("list", { name: "Setup progress" })).toBeVisible();
  expect(screen.queryByRole("heading", { name: "Set up your first call" })).toBeNull();
  expect(screen.getByRole("heading", { level: 1, name: /Use a coding agent/ })).toBeVisible();
  expect(screen.getByRole("heading", { name: /Use a coding agent/ })).toHaveFocus();
  const clients = within(screen.getByRole("tablist", { name: "Coding agent" }));
  expect(clients.getAllByRole("tab").map(tab => tab.textContent)).toEqual(["Codex", "Claude Code", "OpenCode CLI", "Others"]);
  expect(screen.getByRole("link", { name: /vxpipe-flow-editor/ })).toHaveAttribute("href", "https://vxpipe.com/docs/skills");
  for (const [name, add, login] of [
    ["Codex", "codex mcp add vxpipe --url https://vxpipe.example/mcp", "codex mcp login vxpipe"],
    ["Claude Code", "claude mcp add --transport http vxpipe https://vxpipe.example/mcp", "/mcp"],
    ["OpenCode CLI", "opencode mcp add vxpipe --url https://vxpipe.example/mcp", "opencode mcp auth vxpipe"],
    ["Others", "https://vxpipe.example/mcp", "sign in"],
  ]) {
    fireEvent.mouseDown(clients.getByRole("tab", { name }), { button: 0 });
    const panel = within(screen.getByRole("tabpanel", { name }));
    const steps = within(panel.getByRole("list")).getAllByRole("listitem");
    expect(steps).toHaveLength(3);
    expect(steps[0]).toHaveTextContent(add);
    expect(steps[1]).toHaveTextContent(login);
    expect(steps[2]).toHaveTextContent("Allow connection");
  }
  expect(screen.getByRole("button", { name: "Copy MCP URL" })).toBeVisible();
  expect(screen.getByRole("button", { name: "Go to dashboard" })).toBeEnabled();
  fireEvent.click(screen.getByRole("button", { name: "Services" }));
  expect(screen.getByRole("heading", { name: "Connect your services" })).toBeVisible();
  fireEvent.click(screen.getByRole("button", { name: "Platform MCP" }));
  expect(screen.getByRole("heading", { name: /Use a coding agent/ })).toHaveFocus();
  fireEvent.click(screen.getByRole("button", { name: "Back to services" }));
  expect(screen.getByRole("heading", { name: "Connect your services" })).toBeVisible();
  expect(screen.getByRole("button", { name: "Continue to MCP (optional)" })).toHaveFocus();
  expect(screen.queryByRole("tablist", { name: "Coding agent" })).toBeNull();
});

test("both setup tasks can be skipped from the progress list", async () => {
  render(<NavigationJourney initialPath="/getting-started" />);
  const progress = await screen.findByRole("list", { name: "Setup progress" });
  expect(within(progress).getAllByText("Optional")).toHaveLength(2);
  fireEvent.click(screen.getByRole("button", { name: "Platform MCP" }));
  fireEvent.click(screen.getByRole("button", { name: "Go to dashboard" }));
  expect(await screen.findByRole("heading", { name: "Dashboard" })).toBeVisible();
});

test("the compact checklist expands without changing the selected scope", () => {
  render(<NavigationJourney initialPath={namedSetup} />);
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Platform" }), { button: 0 });
  const button = screen.getByRole("button", { name: /Show capabilities/ });
  expect(button).toHaveAttribute("aria-expanded", "false");
  fireEvent.click(button);
  expect(button).toHaveAttribute("aria-expanded", "true");
  expect(screen.getByRole("tab", { name: "Platform" })).toHaveAttribute("aria-selected", "true");
});

test("the sidebar shows coverage without naming the provider or scope and leaves the footer for navigation", () => {
  render(<NavigationJourney initialPath={namedSetup}
    initialSetup={[{ provider: "deepgram", tenantKey: tenants[0].key }, { provider: "jev" }]} />);
  const checklist = screen.getByRole("complementary", { name: "Capabilities" });
  expect(checklist).not.toHaveTextContent(/Deepgram|TypeSafe|Tenant|Platform/);
  expect(screen.queryByText("Using TypeSafe from the platform.")).toBeNull();
  expect(within(checklist).getAllByRole("listitem")).toHaveLength(6);
  for (const name of ["Speech-to-text", "Text-to-speech", "Decision models"]) {
    expect(within(checklist).getByText(name).closest("li")).toHaveTextContent("Covered");
  }
  for (const name of ["Language model", "Speech-to-speech", "Telephony"]) {
    expect(within(checklist).getByText(name).closest("li")).toHaveTextContent("Missing");
  }
  const footer = within(screen.getByRole("contentinfo", { name: "Onboarding actions" }));
  expect(footer.queryByRole("complementary")).toBeNull();
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Platform" }), { button: 0 });
  fireEvent.click(footer.getByRole("button", { name: "Continue to MCP (optional)" }));
  expect(footer.queryByRole("checkbox")).toBeNull();
  fireEvent.click(footer.getByRole("button", { name: "Back to services" }));
  expect(screen.getByRole("tab", { name: "Platform", selected: true })).toBeVisible();
});

test("a service badge lists each capability separately on keyboard focus", async () => {
  render(<NavigationJourney initialPath={namedSetup} />);
  const deepgram = screen.getByRole("button", { name: "Add Deepgram" });
  act(() => deepgram.focus());
  const tooltip = within(await screen.findByRole("tooltip"));
  expect(tooltip.getByText("Capabilities:")).toBeInTheDocument();
  expect(tooltip.getAllByRole("listitem").map(item => item.textContent)).toEqual([
    "Text-to-Speech", "Speech-to-Text",
  ]);
  fireEvent.keyDown(deepgram, { key: "Escape" });
  await waitFor(() => expect(screen.queryByRole("tooltip")).toBeNull());
});

test("tabbing to a badge that scrolls into view still reveals its capabilities", async () => {
  render(<NavigationJourney initialPath={namedSetup} />);
  const twilio = screen.getByRole("button", { name: "Add Twilio" });
  act(() => twilio.focus());
  fireEvent.scroll(screen.getByRole("main", { name: "Onboarding setup" }));
  const tooltip = await screen.findByRole("tooltip");
  expect(within(tooltip).getByRole("listitem")).toHaveTextContent("Telephony");
  expect(twilio).toHaveAttribute("aria-describedby", tooltip.id);
  fireEvent.keyDown(twilio, { key: "Escape" });
  await waitFor(() => expect(screen.queryByRole("tooltip")).toBeNull());
  expect(twilio).toHaveFocus();
});

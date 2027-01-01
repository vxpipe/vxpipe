import { expect, userEvent, waitFor, within } from "storybook/test";
import { SetupStory } from "../SetupStory";
import type { Meta, StoryObj } from "@storybook/react-vite";
import { tenants } from "../../authentication/fixtures";
import { workspaceMeta } from "../workspaceMeta";

const tenantKey = tenants[0].key;
const named = { initialPath: `/t/${tenantKey}/getting-started`, initialTenants: tenants };
const partial = [
  { provider: "deepgram" as const, tenantKey },
  { provider: "jev" as const },
];

const meta = {
  ...workspaceMeta,
  title: "Vxpipe/Console/Tenants/Getting started",
  args: {
    ...workspaceMeta.args,
    theme: "light",
    initialPath: "/getting-started",
    initialTenants: [{ ...tenants[0], name: "Demo" }, ...tenants.slice(1)],
  },
} satisfies Meta<typeof workspaceMeta.component>;
export default meta;
type Story = StoryObj<typeof meta>;

export const GettingStarted: Story = {
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByRole("tab", { name: "This tenant", selected: true })).toBeVisible();
    await expect(canvas.getByRole("button", { name: "Add Deepgram" })).toBeEnabled();
    await expect(canvas.getByRole("complementary", { name: "Capabilities" }))
      .toHaveTextContent("Checklist to help preview capabilities provided by services connected.");
  },
};

export const TenantServices: Story = {
  args: { ...named, initialSetup: partial },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const footer = within(canvas.getByRole("contentinfo", { name: "Onboarding actions" }));
    await expect(canvas.getByRole("button", { name: "Review Deepgram" })).toBeEnabled();
    await expect(footer.getByRole("button", { name: "Continue to MCP (optional)" })).toBeEnabled();
    const checklist = canvas.getByRole("complementary", { name: "Capabilities" });
    await expect(checklist).toHaveTextContent("Speech-to-textCovered");
    await expect(checklist).toHaveTextContent("Language modelMissing");
    await expect(checklist).toHaveTextContent("Decision modelsCovered");
    await expect(checklist).not.toHaveTextContent(/Deepgram|TypeSafe|Platform|Tenant/);
    await expect(canvas.queryByText(/Using .* from the platform/)).toBeNull();
  },
};

export const ServiceCapabilities: Story = {
  args: { ...named, initialSetup: partial },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.hover(canvas.getByRole("button", { name: "Add AssemblyAI" }));
    const tooltip = within(await within(canvasElement.ownerDocument.body).findByRole("tooltip"));
    await expect(tooltip.getByText("Capabilities:")).toBeInTheDocument();
    await expect(tooltip.getAllByRole("listitem").map(item => item.textContent)).toEqual([
      "Text-to-Speech", "Speech-to-Text",
    ]);
  },
};

export const PlatformServices: Story = {
  args: { ...named, initialSetup: [{ provider: "deepgram" }, { provider: "deepseek", tenantKey }] },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const platform = canvas.getByRole("tab", { name: "Platform" });
    await userEvent.click(platform);
    await expect(platform).toHaveAttribute("aria-selected", "true");
    await expect(await canvas.findByRole("button", { name: "Review Deepgram" })).toBeEnabled();
    await expect(canvas.getByRole("button", { name: "Add DeepSeek" })).toBeEnabled();
    await expect(canvas.getByRole("list", { name: "Setup progress" })).toHaveTextContent("ServicesConnected");
  },
};

export const PlatformLoading: Story = {
  args: { ...named, initialSetup: partial, state: "loading" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.click(canvas.getByRole("tab", { name: "Platform" }));
    await expect(await canvas.findByRole("status", { name: "Loading platform services" })).toBeVisible();
    await expect(canvas.getByRole("complementary", { name: "Capabilities" })).toHaveTextContent("Decision modelsCovered");
  },
};

export const PlatformUnavailable: Story = {
  args: { ...named, initialSetup: partial, state: "unavailable" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.click(canvas.getByRole("tab", { name: "Platform" }));
    await expect(await canvas.findByRole("alert")).toHaveTextContent("Could not load platform services");
    await expect(canvas.getByRole("button", { name: "Retry" })).toBeEnabled();
  },
};

export const PlatformCredentialValidation: Story = {
  args: named,
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.click(canvas.getByRole("tab", { name: "Platform" }));
    await userEvent.click(await canvas.findByRole("button", { name: "Add Deepgram" }));
    const page = within(canvasElement.ownerDocument.body);
    await page.findByLabelText("API key");
    const dialog = within(page.getByRole("dialog"));
    await expect(dialog.getByText("Platform connection")).toBeVisible();
    await userEvent.click(dialog.getByRole("button", { name: "Save" }));
    await expect(await dialog.findByRole("alert")).toHaveTextContent("Enter a valid API key");
  },
};

export const PlatformServiceSaved: Story = {
  args: { ...named, initialSetup: partial },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.click(canvas.getByRole("tab", { name: "Platform" }));
    await userEvent.click(await canvas.findByRole("button", { name: "Add Google AI Studio" }));
    const page = within(canvasElement.ownerDocument.body);
    await userEvent.type(await page.findByLabelText("API key"), "fixture");
    await userEvent.click(within(page.getByRole("dialog")).getByRole("button", { name: "Save" }));
    await expect(await canvas.findByRole("button", { name: "Review Google AI Studio" })).toBeVisible();
    await waitFor(() => expect(canvas.getByRole("group", { name: "Platform services" })).toHaveFocus());
    await expect(canvas.getByRole("complementary", { name: "Capabilities" })).toHaveTextContent("Language modelCovered");
    const notice = canvas.getByRole("status", { name: "Notification" });
    const actions = canvas.getByRole("contentinfo", { name: "Onboarding actions" });
    await expect(notice.getBoundingClientRect().bottom).toBeLessThanOrEqual(actions.getBoundingClientRect().top);
  },
};

export const TenantOnly: Story = {
  args: { ...named, persona: "multiple", initialSetup: [{ provider: "openai" }] },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.queryByRole("tab", { name: "Platform" })).toBeNull();
    await expect(canvas.getByRole("button", { name: "Add Deepgram" })).toBeEnabled();
    await expect(canvas.getByRole("list", { name: "Setup progress" })).toHaveTextContent("ServicesConnected");
  },
};

export const ReadOnly: Story = {
  args: { ...named, persona: "service-reader", initialSetup: [{ provider: "deepgram" }] },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.queryByRole("tablist")).toBeNull();
    await expect(canvas.queryByRole("button", { name: /^Add / })).toBeNull();
    await expect(canvas.getByRole("button", { name: "Continue to MCP (optional)" })).toBeEnabled();
  },
};

export const NeedsAttention: Story = {
  args: {
    ...named,
    initialTenants: [{ ...tenants[0], name: "Acme International Customer Support and Operations" }],
    initialSetup: [{ provider: "google" }, { provider: "google", tenantKey, status: "invalid" }, { provider: "twilio" }],
  },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByText("Needs attention")).toBeVisible();
    const checklist = canvas.getByRole("complementary", { name: "Capabilities" });
    await expect(checklist).toHaveTextContent("TelephonyCovered");
    await expect(checklist).toHaveTextContent("Speech-to-textMissing");
    await expect(canvas.getByRole("list", { name: "Setup progress" })).not.toHaveTextContent("ServicesConnected");
  },
};

export const AllCapabilities: Story = {
  args: { ...named, initialSetup: [{ provider: "google", tenantKey }, { provider: "twilio", tenantKey }] },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(canvas.getByRole("complementary", { name: "Capabilities" })).not.toHaveTextContent("Missing");
    await expect(canvas.queryByText(/Voice services ready/)).toBeNull();
    await expect(canvas.getByRole("list", { name: "Setup progress" })).toHaveTextContent("ServicesConnected");
  },
};

export const PlatformMcp: Story = {
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(await canvas.findByRole("button", { name: "Continue to MCP (optional)" })).toBeEnabled();
    await userEvent.click(canvas.getByRole("button", { name: "Platform MCP" }));
    await expect(canvas.getByRole("heading", { name: /Use a coding agent/ })).toHaveFocus();
    await expect(canvas.getByRole("button", { name: "Back to services" })).toBeVisible();
    await expect(canvas.getByRole("button", { name: "Services" })).toBeEnabled();
    await expect(canvas.getByRole("tab", { name: "Codex", selected: true })).toBeVisible();
    const steps = within(canvas.getByRole("tabpanel", { name: "Codex" })).getAllByRole("listitem");
    await expect(steps).toHaveLength(3);
    await expect(steps[2]).toHaveTextContent("Allow connection");
    await expect(canvas.getByText("Install this skill to help your agent use the VxPipe Platform MCP to create and edit flows.")).toBeVisible();
    await expect(canvas.queryByRole("button", { name: "Copy example prompt" })).not.toBeInTheDocument();
    await expect(canvas.getByRole("button", { name: "Go to dashboard" })).toBeEnabled();
  },
};

export const CreatingTenant: Story = {
  parameters: { controls: { include: ["theme"] } },
  render: ({ theme = "light" }) => <SetupStory key={theme} theme={theme} scenario="creating-tenant" />,
};

export const Unavailable: Story = {
  parameters: { controls: { include: ["theme"] } },
  render: ({ theme = "light" }) => <SetupStory key={theme} theme={theme} scenario="unavailable" />,
};

export const FirstInstallation: Story = {
  args: { initialPath: "/tenants", initialTenants: [], theme: "light" },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    await expect(await canvas.findByRole("heading", { name: "We created a demo tenant" })).toBeVisible();
    await expect(canvas.getByRole("heading", { name: "Connect your services" })).toBeVisible();
  },
};

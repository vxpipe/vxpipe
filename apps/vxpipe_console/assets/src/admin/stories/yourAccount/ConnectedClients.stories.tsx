import type { Meta, StoryObj } from "@storybook/react-vite";
import { expect, userEvent, within } from "storybook/test";
import { accessMeta } from "../accessMeta";
import { AuthenticationStory } from "../AuthenticationStory";

const meta = {
  ...accessMeta,
  id: "vxpipe-console-your-account-connections",
  title: "Vxpipe/Console/Your Account/Platform MCP",
  args: { ...accessMeta.args, theme: "light", initialPath: "/account/connections", connectionsScenario: "connected" },
  argTypes: {
    ...accessMeta.argTypes,
    connectionsScenario: {
      control: "select",
      options: ["connected", "empty", "initial", "loading", "unavailable", "revoke-failure", "revoking", "no-endpoint", "long-client"],
    },
  },
  parameters: {
    controls: { include: ["theme", "actor", "connectionsScenario"] },
    docs: { description: { component: "Set up a coding agent or review access granted to MCP clients. The endpoint and connections are examples. Revoking access affects this preview only." } },
  },
  render: (args) => <AuthenticationStory key={JSON.stringify(args)} {...args} />,
} satisfies Meta<typeof AuthenticationStory>;
export default meta;
type Story = StoryObj<typeof meta>;

export const Setup: Story = {
  play: async ({ canvas }) => {
    await expect(canvas.getByRole("heading", { name: "Platform MCP" })).toBeVisible();
    await expect(canvas.getByRole("tab", { name: "Setup", selected: true })).toBeVisible();
    await expect(canvas.getByRole("tab", { name: "Codex", selected: true })).toBeVisible();
    await expect(canvas.getByRole("button", { name: "Copy Codex setup command" })).toBeVisible();
    await expect(canvas.getByRole("button", { name: "Copy Codex sign-in command" })).toBeVisible();
    await expect(canvas.getByText("Install this skill to help your agent use the VxPipe Platform MCP to create and edit flows.")).toBeVisible();
    await expect(canvas.queryByRole("button", { name: "Copy example prompt" })).not.toBeInTheDocument();
  },
};

export const Codex: Story = {
  play: async ({ canvas }) => {
    await userEvent.click(canvas.getByRole("tab", { name: "Others" }));
    await userEvent.keyboard("{Home}");
    await expect(await canvas.findByRole("tabpanel", { name: "Codex" })).toHaveTextContent("codex mcp login vxpipe");
  },
};

export const ClaudeCode: Story = {
  play: async ({ canvas }) => {
    await userEvent.click(canvas.getByRole("tab", { name: "Claude Code" }));
    await expect(canvas.getByRole("tabpanel", { name: "Claude Code" })).toHaveTextContent("/mcp");
  },
};

export const OpenCodeCli: Story = {
  name: "OpenCode CLI",
  play: async ({ canvas }) => {
    await userEvent.click(canvas.getByRole("tab", { name: "OpenCode CLI" }));
    await expect(canvas.getByRole("tabpanel", { name: "OpenCode CLI" })).toHaveTextContent("opencode mcp auth vxpipe");
  },
};

export const Others: Story = {
  play: async ({ canvas }) => {
    await userEvent.click(canvas.getByRole("tab", { name: "Others" }));
    await expect(canvas.getByRole("button", { name: "Copy MCP URL" })).toBeVisible();
    await expect(canvas.getByRole("tabpanel", { name: "Others" })).toHaveTextContent("remote MCP server");
  },
};

const showConnections: Story["play"] = async ({ canvas }) => {
  await userEvent.click(canvas.getByRole("tab", { name: "Connections" }));
  await expect(canvas.getByRole("tabpanel", { name: "Connections" })).toBeVisible();
};

export const Connected: Story = { name: "Connections", play: showConnections };
export const Member: Story = { args: { actor: "member" }, play: showConnections };
export const Empty: Story = { args: { connectionsScenario: "empty" }, play: showConnections };
export const InitialLoad: Story = {
  args: { connectionsScenario: "initial" },
  play: async ({ canvas }) => {
    await expect(canvas.getByRole("status")).toHaveTextContent("Loading Platform MCP");
    await expect(canvas.queryByRole("tablist", { name: "Coding agent" })).not.toBeInTheDocument();
  },
};
export const Loading: Story = { args: { connectionsScenario: "loading" }, play: showConnections };
export const LoadFailure: Story = { args: { connectionsScenario: "unavailable" }, play: showConnections };
export const LongClient: Story = { args: { connectionsScenario: "long-client" }, play: showConnections };
export const SetupUnavailable: Story = {
  args: { connectionsScenario: "no-endpoint" },
  play: async ({ canvas }) => {
    await expect(canvas.getByRole("tab", { name: "Connections", selected: true })).toBeVisible();
    await userEvent.click(canvas.getByRole("tab", { name: "Setup" }));
    await expect(canvas.queryByRole("tablist", { name: "Coding agent" })).not.toBeInTheDocument();
  },
};

const confirmRevoke: Story["play"] = async (context) => {
  await showConnections(context);
  const { canvas } = context;
  await userEvent.click(canvas.getByRole("button", { name: "Revoke access for Codex" }));
  await expect(canvas.getByRole("button", { name: "Cancel" })).toHaveFocus();
};

const revoke: Story["play"] = async (context) => {
  await confirmRevoke(context);
  const dialog = within(context.canvas.getByRole("dialog"));
  await userEvent.click(dialog.getByRole("button", { name: "Revoke access" }));
};

export const ConfirmRevoke: Story = { play: confirmRevoke };
export const RevokeAccess: Story = {
  play: async (context) => {
    await revoke(context);
    await expect(await context.canvas.findByRole("status")).toHaveTextContent("Access revoked for Codex");
    await expect(context.canvas.getByText("Research assistant")).toBeVisible();
  },
};
export const RevokeFailure: Story = { args: { connectionsScenario: "revoke-failure" }, play: revoke };
export const Revoking: Story = { args: { connectionsScenario: "revoking" }, play: revoke };
export const Light: Story = { args: { theme: "light" }, play: showConnections };

export const CancelRevoke: Story = {
  play: async (context) => {
    await confirmRevoke(context);
    await userEvent.keyboard("{Escape}");
    await expect(context.canvas.queryByRole("dialog")).not.toBeInTheDocument();
    await expect(context.canvas.getByRole("button", { name: "Revoke access for Codex" })).toHaveFocus();
  },
};

import { expect, userEvent, within } from "storybook/test";
import type { Meta, StoryObj } from "@storybook/react-vite";
import { tenants } from "../../authentication/fixtures";
import { workspaceMeta } from "../workspaceMeta";

const meta = {
  ...workspaceMeta,
  title: "Vxpipe/Console/Dashboard/Overview",
  args: { ...workspaceMeta.args, recentCallsUnavailable: false },
  argTypes: { ...workspaceMeta.argTypes, recentCallsUnavailable: { control: "boolean" } },
} satisfies Meta<typeof workspaceMeta.component>;
export default meta;
type Story = StoryObj<typeof meta>;

export const Dashboard: Story = {};
export const SingleTenantLogin: Story = { args: { persona: "single", initialPath: "/" } };
export const MixedPermissions: Story = { args: { persona: "mixed", initialPath: "/t/demo_tenant_0001/dashboard" } };
export const ReadOnlyMember: Story = { args: { persona: "member" } };
export const EmptyDashboard: Story = { args: { state: "empty" } };
export const LoadingDashboard: Story = { args: { state: "loading" } };
export const UnavailableDashboard: Story = { args: { state: "unavailable" } };
export const LightDashboard: Story = { args: { theme: "light" } };

// Model the optional release metadata from the authenticated navigation response.
const installed = import.meta.env.STORYBOOK_VXPIPE_VERSION;
const [stable] = installed.split("-", 1);
const [major, minor, patch] = stable.split(".");
const newer = installed === stable ? `${major}.${minor}.${Number(patch) + 1}` : stable;
const release = { latest_version: newer, update_available: true };

export const UpdateAvailable: Story = {
  args: { theme: "light", release },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const menu = canvas.queryByRole("button", { name: "Menu" });
    if (menu) await userEvent.click(menu);
    const notice = await within(canvasElement.ownerDocument.body).findByRole("link", { name: /How to update/ });
    await expect(notice).toHaveAttribute("href", "https://vxpipe.com/en/docs/usage/upgrade");
    await expect(notice).toHaveTextContent(`VxPipe ${newer} is available`);
    await expect(notice).toHaveAttribute("target", "_blank");
  },
};

export const TenantCreatorUpdate: Story = {
  args: {
    theme: "light",
    release,
    identity: {
      directoryAccess: true,
      role: { id: "creator", name: "Tenant creator", kind: null, grants: [{ permission: "tenants.write", scope: "installation" }] },
      user: { id: "creator", email: "creator@example.test", roleId: "creator", enabled: true, memberships: [] },
    },
  },
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const menu = canvas.queryByRole("button", { name: "Menu" });
    if (menu) await userEvent.click(menu);
    const notice = await within(canvasElement.ownerDocument.body).findByRole("link", { name: /How to update/ });
    await expect(notice).toHaveAttribute("href", "https://vxpipe.com/en/docs/usage/upgrade");
  },
};

const noNotice: Story["play"] = async ({ canvasElement }) => {
  const canvas = within(canvasElement);
  await expect(canvas.getByRole("heading", { name: "Dashboard" })).toBeVisible();
  await expect(canvas.queryByText("How to update")).toBeNull();
};

export const UpdateHidden: Story = {
  args: { theme: "light", persona: "multiple", initialPath: `/t/${tenants[0].key}/dashboard`, release },
  play: noNotice,
};

export const UpToDate: Story = {
  args: { theme: "light", release: { ...release, latest_version: stable, update_available: false } },
  play: noNotice,
};

export const UpdateCheckUnavailable: Story = {
  args: { theme: "light", release: undefined },
  play: noNotice,
};

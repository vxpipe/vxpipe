import type { Meta, StoryObj } from "@storybook/react-vite";
import { expect, fn, userEvent, within } from "storybook/test";
import { AgentTranscriptionFieldView } from "./agent-transcription-field";
import { EditorTheme } from "./EditorTheme";
import "../admin.css";

const meta = {
  title: "Vxpipe/Console/Flow Editor/components/Agent transcription",
  component: AgentTranscriptionFieldView,
  args: { status: "loading", providers: {}, path: ["participants", "intake", "capabilities", "speech_to_text"], retry: fn(), onChange: fn(), theme: "light" },
  decorators: [(Story, context) => <EditorTheme theme={context.args.theme}><div className="bg-background p-4 text-foreground max-w-md"><Story /></div></EditorTheme>],
} satisfies Meta<React.ComponentProps<typeof AgentTranscriptionFieldView> & { theme: "light" | "dark" }>;
export default meta;
type Story = StoryObj<typeof meta>;
export const Loading: Story = { play: async ({ canvasElement }) => {
  await expect(within(canvasElement).getByRole("status", { name: "Loading compatible recognizers" })).toBeVisible();
} };
export const Error: Story = { args: { status: "error" }, play: async ({ canvasElement, args }) => {
  await userEvent.click(within(canvasElement).getByRole("button", { name: "Retry" }));
  await expect(args.retry).toHaveBeenCalled();
} };

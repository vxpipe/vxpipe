import { composeStories } from "@storybook/react-vite";
import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, expect, test } from "vitest";
import * as panels from "./SettingsPanels.stories";
import * as agents from "./AgentInspector.stories";

const { SavedVoice, KnownVoicesFixture } = composeStories(panels);
const { VoiceAndModel } = composeStories(agents);
afterEach(cleanup);

test("Google recommends Flash for new synthesis and keeps Flash-Lite and the preview selectable", async () => {
  render(<SavedVoice />);
  const field = within(screen.getByRole("region", { name: "Text-to-Speech (TTS)" }));
  fireEvent.keyDown(field.getByRole("combobox", { name: "Provider" }), { key: "ArrowDown" });
  fireEvent.click(await screen.findByRole("option", { name: "Google AI Studio" }));
  const model = field.getByRole("combobox", { name: "Model" });
  expect(model).toHaveTextContent("Gemini 3.8 Flash TTS");
  fireEvent.keyDown(model, { key: "ArrowDown" });
  const choices = await screen.findAllByRole("option");
  expect(choices[0]).toHaveAccessibleName("Gemini 3.8 Flash TTS (selected)");
  expect(choices[0]).toHaveTextContent("Recommended");
  expect(choices[1]).toHaveAccessibleName("Gemini 3.8 Flash-Lite TTS");
  expect(choices[1]).not.toHaveTextContent("Recommended");
  fireEvent.click(screen.getByRole("option", { name: "Gemini 3.1 Flash TTS Preview" }));
  expect(model).toHaveTextContent("Gemini 3.1 Flash TTS Preview");
  expect(field.getByRole("button", { name: "Voice: Choose a voice" })).toBeVisible();
});

test.each([SavedVoice, VoiceAndModel])("resolves saved voices in $storyName", async Story => {
  render(<Story />);
  expect(await screen.findByRole("button", { name: "Voice: Haley" })).toBeEnabled();
});

test("listed voices can be changed through the production picker", async () => {
  render(<KnownVoicesFixture />);
  fireEvent.click(await screen.findByRole("button", { name: "Voice: Alpha" }));
  fireEvent.click(await screen.findByRole("radio", { name: /Beta/ }));
  fireEvent.click(screen.getByRole("button", { name: "Use voice" }));
  expect(await screen.findByRole("button", { name: "Voice: Beta" })).toBeEnabled();
});

test("the Morse model offers its single catalog voice", async () => {
  const initial = structuredClone(SavedVoice.args.initial!);
  initial.source.defaults!.capabilities!.text_to_speech = { provider: "morse_code_api", model: "morse_v1" };
  render(<SavedVoice initial={initial} />);
  fireEvent.click(await screen.findByRole("button", { name: "Voice: Choose a voice" }));
  fireEvent.click(await screen.findByRole("radio", { name: /Morse 700 Hz/ }));
  fireEvent.click(screen.getByRole("button", { name: "Use voice" }));
  expect(await screen.findByRole("button", { name: "Voice: Morse 700 Hz" })).toBeEnabled();
});

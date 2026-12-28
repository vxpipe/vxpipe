defmodule Vxpipe.Console.AgentModelFieldsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  @moduletag :laws

  # The flag belongs to the effective speech model after inheritance.
  # React tests exercise the catalog lookup, field order and actual controls.
  def active_llm?(mode, requires_llm) do
    mode == :llm or (mode == :speech and requires_llm == true)
  end

  laws "the active language model follows the effective response path" do
    law(standard(flag), expects: active_llm?(:llm, flag))
    law(required(), expects: active_llm?(:speech, true))
    law(self_contained(), expects: not active_llm?(:speech, false))
    law(absent(), expects: not active_llm?(:speech, nil))
  end

  # The editor may carry an explicit voice and backend only within compatible revisions.
  def retain_options?(capability, provider),
    do: capability == :speech_to_speech and (provider == :openai or provider == :google_bidi)

  laws "upgrades keep compatible speech settings" do
    law(upgrade(), expects: retain_options?(:speech_to_speech, :openai))
    law(gemini(), expects: retain_options?(:speech_to_speech, :google_bidi))
    law(other_kind(), expects: not retain_options?(:text_to_speech, :openai))
    law(other_protocol(), expects: not retain_options?(:speech_to_speech, :fish_audio))
  end
end

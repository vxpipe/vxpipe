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

  # This is the publication gate after resolving the speech and LLM overrides
  # independently. Drafts are still editable with an absent language model.
  def can_publish_speech?(requires_llm, selected), do: requires_llm != true or selected == true

  laws "only speech models with an external reply owner require an LLM" do
    law(native(), expects: can_publish_speech?(false, false))
    law(incomplete(), expects: not can_publish_speech?(true, false))
    law(inherited(), expects: can_publish_speech?(true, true))
  end

  def keep_override?(same_connection, compatible, same_options),
    do: not same_connection or (compatible and not same_options)

  laws "matching the default speech model never drops a separate connection" do
    law(distinct(), expects: keep_override?(false, false, true))
    law(inherit(), expects: not keep_override?(true, false, false))
    law(voice(), expects: keep_override?(true, true, false))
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

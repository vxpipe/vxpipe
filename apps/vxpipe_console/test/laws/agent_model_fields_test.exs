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
end

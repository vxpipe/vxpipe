defmodule Vxpipe.Console.PlatformMcpTabsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # The installation supplies the current endpoint. An existing grant may
  # refer to an older resource. React tests check the rendered commands.
  def initial_tab(true), do: :setup
  def initial_tab(false), do: :connections

  def commands?(setup_selected, configured, _has_grant) do
    setup_selected and configured
  end

  laws "setup follows installation configuration independently of account grants" do
    law(configured(), expects: initial_tab(true) == :setup)
    law(unavailable(), expects: initial_tab(false) == :connections)
    law(first_connection(), expects: commands?(true, true, false))
    law(old_grant(grant), expects: not commands?(true, false, grant))
    law(list(configured, grant), expects: not commands?(false, configured, grant))
  end
end

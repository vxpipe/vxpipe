defmodule Vxpipe.Console.FlowJsonKeysTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Model a single prior JSON member. The parser supplies decoded names
  # and distinct object scopes. Equality of values never permits a repeat.
  def unique?(scope, key, scope, key, _equal_values), do: false
  def unique?(_, _, _, _, _), do: true

  laws "an object may contain a participant key only once" do
    law(identical(), expects: not unique?(:agents, :sales, :agents, :sales, true))
    law(distinct(), expects: not unique?(:agents, :sales, :agents, :sales, false))
    law(other_key(same), expects: unique?(:agents, :sales, :agents, :help, same))
    law(other_object(same), expects: unique?(:agents, :sales, :routes, :sales, same))
  end
end

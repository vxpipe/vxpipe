defmodule Vxpipe.Console.FlowTransferEdgesTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Model one canvas edge relative to a single selection. Valid transfers
  # have distinct endpoints. Entry and its optional fallback are locked.
  def visible?(locked, selection) do
    locked or selection == :none or selection == :source or selection == :target
  end

  def dotted?(locked, selection), do: not locked and selection == :source

  laws "a transfer remains visible from both ends and only its sender shows dots" do
    law(overview(), expects: visible?(false, :none) and not dotted?(false, :none))
    law(sender(), expects: visible?(false, :source) and dotted?(false, :source))
    law(receiver(), expects: visible?(false, :target) and not dotted?(false, :target))
    law(unrelated(), expects: not visible?(false, :other))
  end

  laws "entry routes stay visible and distinct from outgoing transfers" do
    law(entry(selection), expects: visible?(true, selection) and not dotted?(true, selection))
  end

  # Breadth-first traversal visits shortest paths first. Model the editor's
  # choice of Dagre inputs, leaving pixel coordinates to the layout engine.
  def place?(seen, valid), do: valid and not seen

  laws "only the first visit to a valid participant can assign a parent" do
    law(first(), expects: place?(false, true))
    law(shared_or_cycle(), expects: not place?(true, true))
    law(dangling(seen), expects: not place?(seen, false))
  end
end

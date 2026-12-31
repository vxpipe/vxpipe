defmodule Vxpipe.Console.FlowEditorRevisionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Browser model of permission to dial after an update. A save can commit
  # even if reading the question IDs fails. Dialing still needs the submitted
  # source to match the live draft after reconciling IDs from that revision.
  def acknowledged?(flow, base, flow, revision, revision, true), do: revision == base + 1
  def acknowledged?(_, _, _, _, _, _), do: false

  laws "a saved edit requires the matching Flow, revision and canonical source" do
    law(saved(), expects: acknowledged?(:a, 2, :a, 3, 3, true))
    law(other(), expects: not acknowledged?(:a, 2, :b, 3, 3, true))
    law(stale(), expects: not acknowledged?(:a, 2, :a, 2, 2, true))
    law(skipped(), expects: not acknowledged?(:a, 2, :a, 4, 4, true))
    law(readback(), expects: not acknowledged?(:a, 2, :a, 3, 2, true))
    law(edited(), expects: not acknowledged?(:a, 2, :a, 3, 3, false))
  end
end

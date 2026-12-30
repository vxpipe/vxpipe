defmodule Vxpipe.Calls.FlowPublicationIssuesLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.FlowPublicationIssues
  @moduletag :laws

  # Tags stand for serialized diagnostics. Engine tests cover the identity
  # of the specific model findings that may be recomputed.
  laws "only current model and caller ID issues replace stored findings" do
    law(all(),
      expects:
        FlowPublicationIssues.combine([:model], [:other], [:caller]) == [:model, :other, :caller]
    )

    law(retained(), expects: FlowPublicationIssues.combine([], [:other], []) == [:other])
    law(now_missing(), expects: FlowPublicationIssues.combine([:model], [], []) == [:model])
    law(clear(), expects: FlowPublicationIssues.combine([], [], []) == [])
  end
end

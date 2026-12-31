defmodule Vxpipe.Calls.FlowPublicationLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.FlowPublication

  @moduletag :laws

  # The repository supplies the exact current event under its writer lock.
  # Runtime tests cover canonicalization and the Engine's effective source choices.
  laws "only a selected writer can replace changed sources on a selected publication" do
    law(repeat(), expects: FlowPublication.transition(true, :selected) == :unchanged)
    law(rollback_repeat(), expects: FlowPublication.transition(true, :legacy) == :unchanged)
    law(republish(), expects: FlowPublication.transition(false, :selected) == :publish)
    law(rollback_changed(), expects: FlowPublication.transition(false, :legacy) == :downgrade)
  end

  # This is only the support and duration check. No validation plan is retained.
  # Runtime tests exercise the actual model diagnostics and publication boundary.
  laws "only an incomplete draft can take the compatibility path on a selected writer" do
    law(valid_draft(), expects: FlowPublication.draft_check_policy(:selected, []) == :selected)

    law(incomplete_draft(),
      expects: FlowPublication.draft_check_policy(:selected, [:missing]) == :legacy
    )

    law(old_writer(), expects: FlowPublication.draft_check_policy(:legacy, []) == :legacy)

    law(old_incomplete(),
      expects: FlowPublication.draft_check_policy(:legacy, [:missing]) == :legacy
    )
  end
end

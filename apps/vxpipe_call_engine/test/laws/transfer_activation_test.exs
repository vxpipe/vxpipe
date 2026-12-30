defmodule Vxpipe.CallEngine.Laws.TransferActivationTest do
  use ExUnit.Case
  use Lynx.Case

  alias Vxpipe.CallEngine.RoomAuthority.ParticipantTransfer.{
    DestinationPreparer,
    RetiringSpeechSource
  }

  @moduletag :laws

  # Project the two records to the fields used after successful preparation.
  # Native agents lack a text activation. Text agents already carry the current ID.
  laws "agent destination generation" do
    law(native_agent(),
      expects:
        DestinationPreparer.bind_activation(%{activation_id: nil}, %{
          participant: %{activation_id: "return"}
        }) === %{activation_id: "return"}
    )

    law(text_agent(),
      expects:
        DestinationPreparer.bind_activation(%{activation_id: "return"}, %{
          participant: %{activation_id: "return"}
        }) === %{activation_id: "return"}
    )
  end

  # The room first matches participant and activation. Equality of the
  # supervisor and request owner determines whose tooling survives.
  laws "a committed transfer retains only its own native tool receipt" do
    law(stale_owner(), expects: RetiringSpeechSource.disposition(false, true, :detach) == :keep)
    law(native(), expects: RetiringSpeechSource.disposition(true, true, :detach) == :retain_tool)

    law(native_swap(),
      expects: RetiringSpeechSource.disposition(true, true, :replace) == :retain_tool
    )

    law(coordinator(), expects: RetiringSpeechSource.disposition(true, false, :detach) == :stop)

    law(coordinator_swap(),
      expects: RetiringSpeechSource.disposition(true, false, :replace) == :replace
    )
  end
end

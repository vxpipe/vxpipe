defmodule Vxpipe.CallEngine.Speech.StartupLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.ChannelFailure

  @moduletag :laws

  # The channel monitors the bound provider. SessionTree confirms startup only
  # after start_link succeeds. Runtime tests cover the actual notification order.
  laws "startup rejection takes precedence over queued evidence only before confirmation" do
    law(rejected(),
      expects:
        ChannelFailure.producer_exit(false, :initialization_failed, false) ==
          {:report, :initialization_failed}
    )

    law(queued(),
      expects:
        ChannelFailure.producer_exit(false, :initialization_failed, true) ==
          {:report, :initialization_failed}
    )

    law(active(),
      expects: ChannelFailure.producer_exit(true, :initialization_failed, false) == :retire
    )

    law(evidence(),
      expects: ChannelFailure.producer_exit(true, :initialization_failed, true) == :drain
    )

    law(other_exit(), expects: ChannelFailure.producer_exit(false, :killed, true) == :drain)
    law(killed(), expects: ChannelFailure.producer_exit(false, :killed, false) == :retire)
  end
end

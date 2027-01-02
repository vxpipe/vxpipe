defmodule Vxpipe.Gateway.RoomAudioIngressLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Media.RoomAudioIngress.PipelineLifecycle

  @moduletag :laws

  # The ingress serializes policy installation. ExUnit exercises actual process
  # shutdown, readiness acknowledgements and delayed callbacks.
  laws "decoder selection for ordinary and prepared policies" do
    law(disabled(running, unchanged),
      expects: PipelineLifecycle.transition(false, running, unchanged) === :disable
    )

    law(rejoin(unchanged),
      expects: PipelineLifecycle.transition(true, false, unchanged) === :replace
    )

    law(rotate(), expects: PipelineLifecycle.transition(true, true, false) === :replace)
    law(retain(), expects: PipelineLifecycle.transition(true, true, true) === :retain)
  end
end

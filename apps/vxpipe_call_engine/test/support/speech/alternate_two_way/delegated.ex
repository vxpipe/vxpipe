defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.Delegated do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol

  def profile do
    %Vxpipe.CallEngine.Speech.TwoWay.Profile{
      protocol: __MODULE__,
      input_rate: 24_000,
      endpointing: :inferred_gap,
      output_rate: 24_000,
      reasoning: :delegated,
      provenance: :locally_measured,
      continuity: :none,
      controls: ["provider"],
      shape: :continuous,
      settlement: :transcript_end,
      barge_in: :provider,
      hold: :mute,
      timing: :fragment,
      tool_cancellation?: false,
      private_notices?: true
    }
  end
end

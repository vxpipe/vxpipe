defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.Continuous do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol

  def profile do
    %Vxpipe.CallEngine.Speech.TwoWay.Profile{
      protocol: __MODULE__,
      input_rate: 16_000,
      output_rate: 24_000,
      reasoning: :native,
      provenance: :locally_measured,
      continuity: :none,
      controls: ["provider"],
      shape: :continuous,
      settlement: :transcript_end,
      barge_in: :provider,
      hold: :mute,
      timing: :local_burst,
      tool_cancellation?: false,
      private_notices?: false
    }
  end
end

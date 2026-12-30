defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.NarrowRealtime do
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
      shape: :turns,
      settlement: :transcript_end,
      barge_in: :room,
      hold: :stop,
      timing: :untimed_final,
      tool_cancellation?: true,
      private_notices?: true,
      input_cutover: :close
    }
  end
end

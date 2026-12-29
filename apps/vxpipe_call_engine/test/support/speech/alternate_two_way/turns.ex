defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.Turns do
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
      controls: ["provider", "external"],
      shape: :turns,
      settlement: :generation_boundary,
      barge_in: :room,
      hold: :stop,
      timing: :optional_word,
      tool_cancellation?: true,
      private_notices?: true,
      audio_only_opening?: true,
      output_on_hold: :drain
    }
  end
end

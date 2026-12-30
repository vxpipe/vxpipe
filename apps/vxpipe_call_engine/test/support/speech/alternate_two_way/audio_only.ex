defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.AudioOnly do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol

  def profile do
    %{
      AlternateTwoWay.Turns.profile()
      | protocol: __MODULE__,
        input_transcript?: false,
        output_transcript?: false
    }
  end
end

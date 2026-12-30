defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.OutputOnly do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol

  def profile do
    %{
      AlternateTwoWay.Turns.profile()
      | protocol: __MODULE__,
        input_transcript?: false,
        output_transcript?: true
    }
  end
end

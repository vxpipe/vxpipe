defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.InputOnly do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol

  def profile do
    %{
      AlternateTwoWay.Turns.profile()
      | protocol: __MODULE__,
        input_transcript?: true,
        output_transcript?: false
    }
  end
end

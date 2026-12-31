defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.AssistedAudio do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol

  def profile,
    do: %{
      AlternateTwoWay.Reply.profile()
      | protocol: __MODULE__,
        input_transcript?: false,
        output_transcript?: false
    }
end

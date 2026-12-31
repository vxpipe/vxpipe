defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.AssistedInput do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol

  def profile,
    do: %{AlternateTwoWay.Reply.profile() | protocol: __MODULE__, output_transcript?: false}
end

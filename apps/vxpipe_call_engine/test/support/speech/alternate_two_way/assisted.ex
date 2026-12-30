defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay.Assisted do
  @moduledoc false
  use Vxpipe.CallEngine.Speech.AlternateTwoWay.Protocol

  def profile, do: %{AlternateTwoWay.Reply.profile() | protocol: __MODULE__}
end

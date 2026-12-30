defmodule Vxpipe.CallEngine.Speech.AlternateSynthesis.Controls do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.AlternateSynthesis
  @derive {Inspect, only: [:model]}
  defstruct [:model, :public, :speech_ref, :api_key]

  def speech_protocol, do: AlternateSynthesis.profile(__MODULE__)
  def new(options), do: AlternateSynthesis.prepare(__MODULE__, options)
  defdelegate settings(config), to: AlternateSynthesis
  def timing, do: :untimed_control
  def accepts?(protocol), do: protocol == __MODULE__
  defdelegate run(config, text, consume), to: AlternateSynthesis
end

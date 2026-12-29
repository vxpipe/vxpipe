defmodule Vxpipe.CallEngine.Speech.AlternateSynthesis.Estimates do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.AlternateSynthesis
  @derive {Inspect, only: [:model]}
  defstruct [:model, :public, :speech_ref, :api_key]

  def speech_protocol, do: AlternateSynthesis.profile(__MODULE__)
  def new(options), do: AlternateSynthesis.prepare(__MODULE__, options)
  defdelegate settings(config), to: AlternateSynthesis
  def timing, do: :estimated_word
  def accepts?(protocol), do: protocol == __MODULE__
  defdelegate run(config, text, consume), to: AlternateSynthesis
end

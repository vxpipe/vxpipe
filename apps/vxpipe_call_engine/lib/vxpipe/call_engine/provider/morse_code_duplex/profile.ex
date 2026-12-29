defmodule Vxpipe.CallEngine.Provider.MorseCodeDuplex.Profile do
  @moduledoc """
  Pure configuration for the Morse duplex provider: the public descriptor facts
  and the raw PCM settings the session derives from them.
  """

  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.Providers.MorseCode.DuplexSTS

  defdelegate models(), to: DuplexSTS
  defdelegate configure(options), to: DuplexSTS, as: :new

  @spec format(Config.t()) :: map()
  def format(config), do: Vxpipe.CallEngine.Speech.TwoWay.Profile.pcm(config.sample_rate)

  @spec segmenter_options(Config.t()) :: keyword()
  def segmenter_options(config) do
    [
      sample_rate: config.sample_rate,
      silence_floor: 0,
      activation_threshold: max(div(config.amplitude, 2), 1),
      deactivation_threshold: max(div(config.amplitude, 4), 0)
    ]
  end
end

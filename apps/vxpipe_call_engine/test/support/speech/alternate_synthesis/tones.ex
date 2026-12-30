defmodule Vxpipe.CallEngine.Speech.AlternateSynthesis.Tones do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{AlternateSynthesis, Models.MorseOptions, Synthesis}
  @derive {Inspect, only: [:model]}
  defstruct [:model, :public, :speech_ref, :api_key]

  def speech_protocol do
    Synthesis.request_protocol(AlternateSynthesis, __MODULE__, {:relay_morse, 1},
      input: MorseOptions,
      sample_rates: [16_000],
      language_source: :none,
      named_only: false,
      voice_catalog: :none,
      timing: :untimed_control
    )
  end

  def new(options), do: AlternateSynthesis.prepare(__MODULE__, options)
  def settings(%{public: list}), do: list
  def settings(%{model: id, options: options}), do: [model: id] ++ options
  def timing, do: :untimed_control
  def accepts?(protocol), do: protocol == __MODULE__
  defdelegate run(config, text, consume), to: AlternateSynthesis
end

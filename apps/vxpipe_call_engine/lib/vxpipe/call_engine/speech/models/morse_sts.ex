defmodule Vxpipe.CallEngine.Speech.Models.MorseSTS do
  @moduledoc "Signal parameters and conversation controls for local Morse speech."
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{Models.MorseOptions, TwoWay}

  def variant(:local),
    do: signal("Morse", ["provider", "external", "hybrid"], :turns, :untimed_control)

  def variant(:duplex),
    do: signal("Morse duplex", ["provider"], :continuous, :local_word)

  def variant(_), do: nil

  defp signal(name, controls, shape, timing) do
    %TwoWay{
      name: name,
      voice_source: :none,
      voice_default: nil,
      controls: controls,
      input_rate: Config.default_sample_rate(),
      output_rate: Config.default_sample_rate(),
      sample_rates: Config.sample_rates(),
      shape: shape,
      settlement: :transcript_end,
      timing: timing,
      reasoning: :native
    }
  end

  def selection_keys(:local), do: Config.option_keys() ++ [:turn_control]
  def selection_keys(:duplex), do: Config.option_keys()

  def settings(%{variant: :local} = offer, options) do
    {turn, signal} = Keyword.pop(options, :turn_control, "provider")

    with true <- turn in offer.rules.controls,
         {:ok, %{config: config}} <- MorseOptions.public_options(offer, signal) do
      {:ok, Map.put(Map.from_struct(config), :turn_control, turn)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def settings(%{variant: :duplex} = offer, options) do
    {yield?, rest} = Keyword.pop(options, :yield?, true)
    {clock, rest} = Keyword.pop(rest, :clock, :realtime)
    {scripted?, signal} = Keyword.pop(rest, :scripted_closes?, false)

    with true <- is_boolean(yield?) and clock in [:realtime, :manual],
         true <- is_boolean(scripted?) and (not scripted? or clock == :manual),
         {:ok, %{config: config}} <- MorseOptions.public_options(offer, signal),
         true <- config.amplitude >= 2 do
      settings = Map.merge(Map.from_struct(config), %{clock: clock, yield?: yield?})
      {:ok, if(scripted?, do: Map.put(settings, :scripted_closes?, true), else: settings)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end
end

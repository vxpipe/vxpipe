defmodule Vxpipe.CallEngine.Speech.Models.MorseSTS do
  @moduledoc "Signal parameters and conversation controls for local Morse speech."
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{Models.MorseOptions, TwoWay}

  def variant(:local) do
    %TwoWay{
      name: "Morse",
      voice_source: :none,
      voice_default: nil,
      controls: ["provider", "external", "hybrid"],
      input_rate: Config.default_sample_rate(),
      output_rate: Config.default_sample_rate(),
      sample_rates: Config.sample_rates(),
      shape: :turns,
      settlement: :transcript_end,
      timing: :untimed_control,
      reasoning: :native
    }
  end

  def variant(_), do: nil

  def selection_keys(:local), do: Config.option_keys() ++ [:turn_control]

  def settings(%{variant: :local} = offer, options) do
    {turn, signal} = Keyword.pop(options, :turn_control, "provider")

    with true <- turn in offer.rules.controls,
         {:ok, %{config: config}} <- MorseOptions.public_options(offer, signal) do
      {:ok, Map.put(Map.from_struct(config), :turn_control, turn)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end
end

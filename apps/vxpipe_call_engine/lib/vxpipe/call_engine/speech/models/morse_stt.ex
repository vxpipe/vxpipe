defmodule Vxpipe.CallEngine.Speech.Models.MorseSTT do
  @moduledoc "Local adjustable Morse decoding and the fixed hosted V1 recognition profile."
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{Models.MorseOptions, Recognition}

  def silence_seconds(:v1), do: 0.84

  def variant(:local) do
    %Recognition{
      name: "Morse",
      languages: [],
      max_hints: 0,
      input: MorseOptions,
      sample_rates: Config.sample_rates(),
      controls: [:finite_input]
    }
  end

  def variant(:v1) do
    %Recognition{
      name: "MorseCodeApiSTT",
      languages: [],
      max_hints: 0,
      input: Recognition.Automatic,
      controls: []
    }
  end

  def variant(_), do: nil
end

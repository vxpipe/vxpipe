defmodule Vxpipe.CallEngine.Speech.Models.MorseTranscribe do
  @moduledoc "Fixed 16 kHz Morse recognition with committed silence boundaries."
  alias Vxpipe.CallEngine.Speech.Recognition

  def silence_seconds(:v1), do: 0.84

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

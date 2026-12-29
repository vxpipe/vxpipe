defmodule Vxpipe.CallEngine.Speech.Models.MorseTTS do
  @moduledoc "Adjustable Morse encoding and the fixed hosted 700 Hz synthesis profile."
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{Models.MorseOptions, Synthesis}

  def variant(:local) do
    %Synthesis{
      name: "Morse",
      voice_parameter: nil,
      voice_default: nil,
      sample_rate: Config.default_sample_rate(),
      sample_rates: Config.sample_rates(),
      input: MorseOptions,
      timing: :untimed_control
    }
  end

  def variant(:v1) do
    %Synthesis{
      name: "MorseCodeApiTTS",
      voice_default: "morse",
      voice_names: ["morse"],
      named_only: true,
      rate_option?: true,
      sample_rate: 16_000,
      sample_rates: [8_000, 16_000, 24_000, 48_000],
      timing: :untimed_control
    }
  end

  def variant(_), do: nil

  def voice_label("morse"), do: "Morse 700 Hz"
  def valid_voice?(:v1, "morse"), do: true
  def valid_voice?(_, _), do: false

  def valid_text?(text),
    do:
      is_binary(text) and byte_size(text) <= 4_096 and String.valid?(text) and
        String.trim(text) != ""
end

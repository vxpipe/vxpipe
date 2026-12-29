defmodule Vxpipe.CallEngine.Speech.Models.MorseTTS do
  @moduledoc "Fixed 700 Hz Morse synthesis with untimed playback."
  alias Vxpipe.CallEngine.Speech.Synthesis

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

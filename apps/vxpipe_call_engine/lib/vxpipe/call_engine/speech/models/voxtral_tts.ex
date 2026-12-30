defmodule Vxpipe.CallEngine.Speech.Models.VoxtralTTS do
  @moduledoc "Voxtral synthesis variants and supported input text languages."
  alias Vxpipe.CallEngine.Speech.Synthesis

  def variant(:mini_3) do
    %Synthesis{
      name: "Voxtral Mini TTS 3 (preview)",
      voice_default: "voice_447",
      sample_rate: 24_000,
      sample_rates: [24_000],
      rate_option?: true,
      languages: ~w(ar ca de en es fr hi hu it ja ko nl no pl pt ro ru tr uk vi zh),
      language_default: "input_text",
      timing: :untimed_socket
    }
  end

  def variant(_), do: nil

  def valid_voice?(:mini_3, voice) when is_binary(voice),
    do: Regex.match?(~r/\Avoice_[0-9]{1,8}\z/, voice)

  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "" and byte_size(text) <= 4_000 and
         String.length(text) <= 1_000, do: :ok, else: {:error, :invalid_text}
  end

  def validate_text(_text), do: {:error, :invalid_text}
end

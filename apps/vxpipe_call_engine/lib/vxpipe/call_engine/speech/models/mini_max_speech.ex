defmodule Vxpipe.CallEngine.Speech.Models.MiniMaxSpeech do
  @moduledoc "MiniMax Speech synthesis variants and language codes."
  alias Vxpipe.CallEngine.Speech.Synthesis

  def variant(:turbo_2_8) do
    %Synthesis{
      name: "Speech 2.8 Turbo",
      voice_default: "English_expressive_narrator",
      sample_rate: 16_000,
      sample_rates: [16_000, 24_000],
      rate_option?: true,
      languages:
        ~w(af ar bg ca cmn cs da de el en es fa fi fil fr he hi hr hu id it ja ko ms nl nn no pl pt ro ru sk sl sv ta th tr uk vi yue zh),
      language_default: "automatic",
      timing: :word
    }
  end

  def variant(_), do: nil

  def valid_voice?(:turbo_2_8, id),
    do:
      is_binary(id) and byte_size(id) in 1..128 and String.valid?(id) and String.trim(id) != "" and
        not Regex.match?(~r/[[:cntrl:]]/, id)

  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "" and byte_size(text) <= 4_000 and
         String.length(text) <= 1_000, do: :ok, else: {:error, :invalid_text}
  end

  def validate_text(_text), do: {:error, :invalid_text}
end

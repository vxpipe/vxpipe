defmodule Vxpipe.CallEngine.Speech.Models.InworldTTS do
  @moduledoc "Inworld TTS-2 synthesis rules."
  alias Vxpipe.CallEngine.Speech.Synthesis

  # Inworld evaluated TTS-2 languages, November 2026.
  def variant(:v2) do
    %Synthesis{
      name: "Inworld TTS-2",
      voice_default: "Ashley",
      sample_rate: 16_000,
      sample_rates: [8_000, 16_000, 24_000, 48_000],
      rate_option?: true,
      languages:
        ~w(ar ar-001 ar-EG de de-DE en en-AU en-CA en-GB en-IE en-IN en-NZ en-SG en-US en-ZA es es-419 es-ES es-MX fr fr-CA fr-FR he he-IL hi hi-IN it it-IT ja ja-JP ko ko-KR nl nl-BE nl-NL pl pl-PL pt pt-BR pt-PT ru ru-RU zh zh-CN),
      language_default: "automatic",
      timing: :word
    }
  end

  def variant(_), do: nil

  def valid_voice?(:v2, id), do: Vxpipe.CallEngine.VoiceCatalog.Query.valid_id?(id)
  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "" and byte_size(text) <= 4_000 and
         String.length(text) <= 1_000, do: :ok, else: {:error, :invalid_text}
  end

  def validate_text(_text), do: {:error, :invalid_text}
end

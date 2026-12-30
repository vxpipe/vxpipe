defmodule Vxpipe.CallEngine.Speech.Models.AssemblyAITTS do
  @moduledoc "AssemblyAI synthesis model variants."
  alias Vxpipe.CallEngine.Speech.Synthesis

  def variant(:v1) do
    %Synthesis{
      name: "AssemblyAI TTS 1",
      voice_default: "aai-kyla",
      sample_rate: 16_000,
      sample_rates: [16_000, 24_000],
      rate_option?: true,
      languages: ~w(en es de it pt fr),
      language_default: "provider",
      timing: :word
    }
  end

  def variant(_), do: nil

  def valid_voice?(:v1, id), do: Vxpipe.CallEngine.VoiceCatalog.Query.valid_id?(id)
  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) and byte_size(text) in 1..8000 do
    if String.valid?(text) and String.trim(text) != "" and
         length(String.to_charlist(text)) <= 2000, do: :ok, else: {:error, :invalid_text}
  end

  def validate_text(_), do: {:error, :invalid_text}
end

defmodule Vxpipe.CallEngine.Speech.Models.ElevenTTS do
  @moduledoc "Eleven Flash and Multilingual synthesis choices."
  alias Vxpipe.CallEngine.Speech.Synthesis

  @flash ~w(en ja zh de hi fr ko pt it es id nl tr fil pl sv bg ro ar cs el fi hr ms sk da ta uk ru hu no vi)

  def variant(:flash_v2_5),
    do: %{rules("Eleven Flash v2.5") | languages: @flash, language_default: "automatic"}

  def variant(:multilingual_v2), do: rules("Eleven Multilingual v2")
  def variant(_), do: nil

  defp rules(name) do
    %Synthesis{
      name: name,
      voice_default: "JBFqnCBsd6RMkjVDRZzb",
      voice_required?: true,
      sample_rate: 16_000,
      sample_rates: [8_000, 16_000, 24_000, 48_000],
      rate_option?: true,
      timing: :character
    }
  end

  def valid_voice?(_, voice) when is_binary(voice),
    do: Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, voice)

  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "" and byte_size(text) <= 4_000 and
         String.length(text) <= 1_000,
       do: :ok,
       else: {:error, :invalid_text}
  end

  def validate_text(_text), do: {:error, :invalid_text}
end

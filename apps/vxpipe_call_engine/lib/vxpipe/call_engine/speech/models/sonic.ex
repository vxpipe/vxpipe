defmodule Vxpipe.CallEngine.Speech.Models.Sonic do
  @moduledoc "Sonic synthesis variants and their accepted language and voice choices."
  alias Vxpipe.CallEngine.Speech.Synthesis

  @languages ~w(en de es fr ja pt zh hi ko it nl pl ru sv tr tl bg ro ar cs el fi hr ms sk da ta uk hu no vi bn th he ka id te gu kn ml mr pa)
  @locales @languages ++
             ~w(or ur bg-BG bn-IN cs-CZ da-DK de-DE el-GR en-AU en-CA en-GB en-IE en-IN en-NZ en-SG en-US en-ZA es-ES es-MX es-US fi-FI fr-CA fr-FR gu-IN he-IL hi-IN hr-HR hu-HU id-ID it-IT ja-JP ka-GE kn-IN ko-KR ml-IN mr-IN ms-MY nl-BE nl-NL no-NO or-IN pa-IN pl-PL pt-BR pt-PT ro-RO ru-RU sk-SK sv-SE ta-IN te-IN th-TH tl-PH tr-TR uk-UA ur-IN vi-VN zh-CN)

  def variant(:v3), do: rules("Sonic 3", @languages)
  def variant(:v3_5), do: rules("Sonic 3.5", @languages)
  def variant(:v3_6), do: rules("Sonic 3.6", @locales)
  def variant(:v3_6_2026_08_27), do: rules("Sonic 3.6 (2026-08-27)", @locales)
  def variant(_), do: nil

  defp rules(name, languages) do
    %Synthesis{
      name: name,
      voice_default: "db6b0ed5-d5d3-463d-ae85-518a07d3c2b4",
      voice_required?: true,
      sample_rate: 16_000,
      sample_rates: [8_000, 16_000, 24_000, 48_000],
      rate_option?: true,
      languages: languages,
      language_default: "provider",
      timing: :word
    }
  end

  def valid_voice?(_, voice) when is_binary(voice),
    do: Regex.match?(~r/\A[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z/, voice)

  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "" and byte_size(text) <= 4_000 and
         String.length(text) <= 1_000, do: :ok, else: {:error, :invalid_text}
  end

  def validate_text(_text), do: {:error, :invalid_text}
end

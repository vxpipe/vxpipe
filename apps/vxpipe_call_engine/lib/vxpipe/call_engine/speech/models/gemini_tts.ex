defmodule Vxpipe.CallEngine.Speech.Models.GeminiTTS do
  @moduledoc "Gemini Flash speech synthesis shared across hosts."
  alias Vxpipe.CallEngine.Speech.{Models.GeminiVoices, Synthesis}

  @languages ~w(af-ZA am-ET ar-001 ar-EG az-AZ be-BY bg-BG bn-BD ca-ES ceb-PH cmn-CN cmn-tw cs-CZ da-DK de-DE el-GR en-AU en-GB en-IN en-US es-419 es-ES es-MX et-EE eu-ES fa-IR fi-FI fil-PH fr-CA fr-FR gl-ES gu-IN he-IL hi-IN hr-HR ht-HT hu-HU hy-AM id-ID is-IS it-IT ja-JP jv-JV ka-GE kn-IN ko-KR kok-IN la-VA lb-LU lo-LA lt-LT lv-LV mai-IN mg-MG mk-MK ml-IN mn-MN mr-IN ms-MY my-MM nb-NO ne-NP nl-NL nn-NO or-IN pa-IN pl-PL ps-AF pt-BR pt-PT ro-RO ru-RU sd-IN si-LK sk-SK sl-SI sq-AL sr-RS sv-SE sw-KE ta-IN te-IN th-TH tr-TR uk-UA ur-PK vi-VN)

  def variant(:flash_3_1_preview) do
    %Synthesis{
      name: "Gemini 3.1 Flash TTS Preview",
      voice_default: "Kore",
      voice_names: GeminiVoices.names(),
      sample_rate: 24_000,
      sample_rates: [24_000],
      languages: @languages,
      language_default: "automatic",
      input_text_fallback?: true,
      timing: :untimed_socket
    }
  end

  def variant(_), do: nil

  def valid_voice?(:flash_3_1_preview, voice) when is_binary(voice),
    do: byte_size(voice) in 1..128 and Regex.match?(~r/\A[A-Za-z][A-Za-z0-9_-]*\z/, voice)

  def valid_voice?(_, _), do: false

  def validate_text(text) when is_binary(text) and byte_size(text) in 1..4_000 do
    if String.valid?(text) and String.trim(text) != "" and String.length(text) <= 1_000,
      do: :ok,
      else: {:error, :invalid_text}
  end

  def validate_text(_), do: {:error, :invalid_text}
end

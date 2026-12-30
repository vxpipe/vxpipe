defmodule Vxpipe.CallEngine.Speech.Models.GeminiTranscribe do
  @moduledoc "Gemini Transcribe Live with ordered locale hints and automatic detection."
  alias Vxpipe.CallEngine.Speech.Recognition

  @languages ~w(af-ZA am-ET ar-EG as-IN az-AZ be-BY bg-BG bn-BD bn-IN bs-BA ca-ES ceb cmn-Hans-CN cs-CZ da-DK de-DE el-GR en-GB en-IN en-US es-419 es-ES es-US et-EE fa-IR fi-FI fil-PH fr-FR gl-ES gu-IN ha-NG he-IL hi-IN hr-HR hu-HU hy-AM id-ID is-IS it-IT ja-JP jv-ID ka-GE kea-CV kk-KZ km-KH kn-IN ko-KR ky-KG ln-CD lt-LT lv-LV mk-MK ml-IN mn-MN mr-IN ms-MY mt-MT my-MM nb-NO ne-NP nl-NL or-IN pa-Guru-IN pa-IN pl-PL pt-BR pt-PT ro-RO ru-RU rup-BG sd-Arab-IN sk-SK sl-SI sr-RS sv-SE sw-KE te-IN tg-TJ th-TH tr-TR uk-UA uz-UZ vi-VN yue-Hant-HK)

  def variant(:live_3_5) do
    %Recognition{
      name: "Gemini 3.5 Transcribe Live",
      languages: @languages,
      max_hints: :all,
      input: __MODULE__,
      controls: [:force_end_turn]
    }
  end

  def variant(_), do: nil

  defdelegate selection(offer, selection), to: Recognition

  def public_options(offer, options) do
    case Recognition.public_options(offer, options) do
      {:ok, %{languages: []} = public} -> {:ok, Map.delete(public, :languages)}
      result -> result
    end
  end
end

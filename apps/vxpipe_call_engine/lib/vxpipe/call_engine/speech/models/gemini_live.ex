defmodule Vxpipe.CallEngine.Speech.Models.GeminiLive do
  @moduledoc "Gemini Live models, including continuous Duplex interactions."
  alias Vxpipe.CallEngine.Speech.{Models.GeminiVoices, TwoWay}

  @languages ~w(af ak am ar as az be bg bn bs ca ceb cs cy da de el en en-AU en-GB en-IN en-NG en-SG en-US es et eu fa fi fil fo fr fy ga gl gu ha he hi hr hu hy id is it ja ka kk km kn ko ku ky lo lt lv mi mk ml mn mr ms mt my nb ne nl no om or pa pl ps pt-BR pt-PT qu rm ro ru rw sd si sk sl so sq sr st sv sw ta te tg th tk tn tr uk ur uz vi wo yo zh-Hans zh-Hant zu)
  @voice_pattern ~r/\A[A-Za-z][A-Za-z0-9_-]*\z/

  def variant(:live_1), do: turns(:live_1, "Gemini Live 1")
  def variant(:live_4), do: turns(:live_4, "Gemini 4 Live")
  def variant(:live_3_8), do: turns(:live_3_8, "Gemini 3.8 Live")

  def variant(:duplex_1) do
    %TwoWay{
      name: "Gemini Live Duplex 1",
      voice_default: "Fola",
      voice_source: :extended,
      languages: @languages,
      language_default: "en-US",
      language_required?: true,
      controls: ["provider"],
      input_rate: 16_000,
      output_rate: 24_000,
      shape: :continuous,
      settlement: :transcript_end,
      timing: :local_burst,
      reasoning: :native
    }
  end

  def variant(_), do: nil

  defp turns(variant, name) do
    extended = extended_voices?(variant)

    %TwoWay{
      name: name,
      voice_default: "Kore",
      voice_source: if(extended, do: :extended, else: :named),
      voice_names: if(extended, do: [], else: GeminiVoices.names()),
      languages: if(extended, do: @languages, else: []),
      language_default: if(extended, do: "en-US"),
      controls: ["provider", "external"],
      input_rate: 16_000,
      output_rate: 24_000,
      shape: :turns,
      settlement: :generation_boundary,
      timing: :optional_word,
      reasoning: :native
    }
  end

  def extended_voices?(variant), do: variant in [:live_1, :live_4, :duplex_1]

  def valid_voice?(_, id), do: preset?(id)

  def preset?(id) when is_binary(id) do
    byte_size(id) in 1..64 and Regex.match?(@voice_pattern, id) and
      not String.starts_with?(id, ["voice_", "voicekey_"])
  end

  def preset?(_), do: false
end

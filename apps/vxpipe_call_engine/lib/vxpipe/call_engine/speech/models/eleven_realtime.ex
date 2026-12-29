defmodule Vxpipe.CallEngine.Speech.Models.ElevenRealtime do
  @moduledoc "Eleven Realtime voice, transcription and turn rules for Mini and Max."
  alias Vxpipe.CallEngine.Speech.TwoWay

  @languages ~w(af am ar as ast az be bg bn bs ca ceb ckb cs cy da de el en es et fa ff fi fil fr gl gu ha he hi hr hu hy id is it ja jv ka kam kk kn ko ky lb lg ln lo lt lv mi mk ml mn mr ms mt my ne nl no oc or pa pl ps pt pt-br ro ru sd sk sl sn so sr sv sw ta te tg th tr uk ur uz vi wo yue zh zu)

  def variant(:v1_mini), do: realtime("Eleven Realtime v1 Mini")
  def variant(:v1_max), do: realtime("Eleven Realtime v1 Max")
  def variant(_), do: nil

  def valid_voice?(_, id),
    do: is_binary(id) and byte_size(id) in 1..64 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id)

  # Low-level sessions accept language tags outside the curated Flow catalog.
  def valid_language?(_, code),
    do: is_binary(code) and Regex.match?(~r/\A[a-z]{2,3}(-[a-z]{2})?\z/, code)

  defp realtime(name) do
    %TwoWay{
      name: name,
      voice_default: "brian",
      voice_source: :account,
      controls: ["provider"],
      input_rate: 24_000,
      output_rate: 24_000,
      shape: :turns,
      settlement: :transcript_end,
      timing: :untimed_final,
      reasoning: :native,
      languages: @languages,
      language_default: "en",
      direct_language?: true
    }
  end
end

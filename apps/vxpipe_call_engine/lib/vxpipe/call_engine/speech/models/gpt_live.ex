defmodule Vxpipe.CallEngine.Speech.Models.GPTLive do
  @moduledoc "Voice model revisions and their delegated reasoning defaults."
  alias Vxpipe.CallEngine.Speech.TwoWay

  @voices ~w(alloy ash ballad beacon bossa brise calandria cedar cinder compas coral delta destello echo flitz gleam halo harema hornero juni luciernaga marin meridian nira noeul nuri pearl quartz ripple sage shida shimmer sillage stone tempo verse vesper willow)
  @voice_pattern ~r/\A[A-Za-z][A-Za-z0-9_-]*\z/
  @backend_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

  def variant(:live_1), do: live(:live_1, "GPT-Live 1")
  def variant(:live_1_1), do: live(:live_1_1, "GPT-Live 1.1")
  def variant(:live_1_2), do: live(:live_1_2, "GPT-Live 1.2")
  def variant(_), do: nil

  def default_backend(:live_1), do: "gpt-5"
  def default_backend(:live_1_1), do: "gpt-6-luna"
  def default_backend(:live_1_2), do: "gpt-6-luna"
  def default_backend(_), do: nil

  def voice_label(name), do: String.capitalize(name)

  def valid_voice?(_, id),
    do: is_binary(id) and byte_size(id) in 1..64 and Regex.match?(@voice_pattern, id)

  def valid_backend?(_, id),
    do: is_binary(id) and byte_size(id) in 1..128 and Regex.match?(@backend_pattern, id)

  defp live(version, name) do
    %TwoWay{
      name: name,
      backend_default: default_backend(version),
      voice_default: "marin",
      voice_source: :named,
      voice_names: @voices,
      controls: ["provider"],
      input_rate: 24_000,
      output_rate: 24_000,
      shape: :continuous,
      settlement: :transcript_end,
      timing: :fragment,
      reasoning: :delegated
    }
  end
end

defmodule Vxpipe.CallEngine.Speech.Models.FishLive do
  @moduledoc "Fish Live conversation with a separate agent writing the replies."
  alias Vxpipe.CallEngine.Speech.TwoWay

  def variant(:live_3) do
    %TwoWay{
      name: "Live 3",
      voice_default: "1c8ce946e6c847e6a3b32a88cce2a1e4",
      voice_source: :account,
      controls: ["provider"],
      input_rate: 16_000,
      output_rate: 24_000,
      shape: :continuous,
      settlement: :generation_boundary,
      timing: :receipt,
      reasoning: :agent,
      languages: ~w(en zh ja es pt fr de ko),
      language_default: "en",
      language_required?: true
    }
  end

  def variant(_), do: nil

  def valid_voice?(:live_3, id) when is_binary(id), do: Regex.match?(~r/\A[0-9a-f]{32}\z/, id)
  def valid_voice?(_, _), do: false
end

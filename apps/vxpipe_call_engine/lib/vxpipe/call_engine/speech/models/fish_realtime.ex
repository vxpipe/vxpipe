defmodule Vxpipe.CallEngine.Speech.Models.FishRealtime do
  @moduledoc "Fish Realtime speech with native responses and automatic language selection."
  alias Vxpipe.CallEngine.Speech.{Models.FishLanguages, TwoWay}

  def variant(:mini_1) do
    %TwoWay{
      name: "Realtime1-Mini",
      voice_default: "2321552f1b0d4120b89e59a108bfa9d7",
      voice_source: :account,
      controls: ["provider"],
      input_rate: 16_000,
      output_rate: 24_000,
      shape: :turns,
      settlement: :transcript_end,
      timing: :untimed_final,
      reasoning: :native,
      languages: FishLanguages.codes(),
      language_default: "automatic"
    }
  end

  def variant(_), do: nil

  def valid_voice?(:mini_1, id) when is_binary(id), do: Regex.match?(~r/\A[0-9a-f]{32}\z/, id)
  def valid_voice?(_, _), do: false
end

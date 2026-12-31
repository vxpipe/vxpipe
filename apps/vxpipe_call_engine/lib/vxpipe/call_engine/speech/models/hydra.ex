defmodule Vxpipe.CallEngine.Speech.Models.Hydra do
  @moduledoc "Smallest.ai Hydra's conversational voices and media contract."
  alias Vxpipe.CallEngine.Speech.TwoWay

  @voices ~w(zoe maya elena ivy grace alex aria leo sam kai arabella cressida elowen sophie callum caspian cormac everett rupert)

  def variant(:v1_1) do
    %TwoWay{
      name: "Hydra v1.1",
      voice_default: "zoe",
      voice_source: :named,
      voice_names: @voices,
      controls: ["provider"],
      input_rate: 16_000,
      output_rate: 16_000,
      shape: :continuous,
      settlement: :generation_boundary,
      timing: :untimed_final,
      reasoning: :native
    }
  end

  def variant(_), do: nil
  def voice_label(id), do: String.capitalize(id)
  def valid_voice?(:v1_1, id), do: id in @voices
  def valid_voice?(_, _), do: false
end

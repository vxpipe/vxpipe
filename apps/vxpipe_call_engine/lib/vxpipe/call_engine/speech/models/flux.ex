defmodule Vxpipe.CallEngine.Speech.Models.Flux do
  @moduledoc "Flux recognition variants shared by serving providers."
  alias Vxpipe.CallEngine.Speech.ConversationLanguages

  @languages ~w(en es fr de hi ru pt ja it nl)
  def variant(:english), do: %{name: "Flux General English", max_hints: 0, fixed_language: "en"}
  def variant(:multi), do: %{name: "Flux General Multilingual", max_hints: :all}
  def variant(_), do: nil

  def languages(:english), do: ["en"]

  def languages(:multi) do
    Enum.filter(ConversationLanguages.supported_tags(), fn tag ->
      hd(String.split(tag, "-", parts: 2)) in @languages
    end)
  end

  def encodings, do: [:linear16, :opus]
  def controls, do: [:force_end_turn, :eager_end, :resume]
end

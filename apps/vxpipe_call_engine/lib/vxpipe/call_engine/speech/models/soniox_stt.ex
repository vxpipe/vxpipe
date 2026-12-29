defmodule Vxpipe.CallEngine.Speech.Models.SonioxSTT do
  @moduledoc "Shared Soniox real-time transcription variants."
  alias Vxpipe.CallEngine.Speech.Recognition

  def variant(:v6) do
    %Recognition{
      name: "Soniox STT v6",
      languages: Vxpipe.CallEngine.Speech.Models.SonioxLanguages.codes(),
      max_hints: :all,
      controls: [:finite_input],
      numeric_rate?: true,
      preference: :mandarin
    }
  end

  def variant(_), do: nil
end

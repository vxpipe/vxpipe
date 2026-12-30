defmodule Vxpipe.CallEngine.Speech.Models.FishTranscribe do
  @moduledoc "Transcribe Stream detects the input language automatically."
  alias Vxpipe.CallEngine.Speech.Recognition

  def variant(:stream_1) do
    %Recognition{
      name: "Transcribe Stream 1 (preview, automatic language detection)",
      languages: [],
      max_hints: 0,
      detected: :automatic,
      input: Recognition.Automatic,
      controls: [:finite_input, :force_end_turn]
    }
  end

  def variant(_), do: nil
end

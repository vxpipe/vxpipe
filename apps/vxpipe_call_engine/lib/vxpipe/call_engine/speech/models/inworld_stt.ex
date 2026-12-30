defmodule Vxpipe.CallEngine.Speech.Models.InworldSTT do
  @moduledoc "Inworld STT-1 recognition with automatic or manually delimited turns."
  alias Vxpipe.CallEngine.Speech.Recognition

  def variant(:v1) do
    %Recognition{
      name: "Inworld STT-1",
      languages:
        ~w(ar yue zh cs da nl en fil fi fr de el hi hu id it ja ko mk ms fa pl pt ro ru es sv th tr vi),
      max_hints: 1,
      preference: :mandarin,
      input: Recognition.TurnDetection,
      controls: [:finite_input, :force_end_turn]
    }
  end

  def variant(_), do: nil
end

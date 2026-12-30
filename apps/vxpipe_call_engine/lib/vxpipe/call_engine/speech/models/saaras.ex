defmodule Vxpipe.CallEngine.Speech.Models.Saaras do
  @moduledoc "Saaras v4 recognition with automatic or manually delimited turns."
  alias Vxpipe.CallEngine.Speech.Recognition

  def variant(:v4) do
    %Recognition{
      name: "Saaras v4",
      languages:
        ~w(en-IN hi-IN bn-IN kn-IN ml-IN mr-IN or-IN pa-IN ta-IN te-IN gu-IN ur-IN ne-IN kok-IN ks-IN sd-IN sa-IN sat-IN mni-IN brx-IN mai-IN doi-IN as-IN),
      max_hints: 1,
      preference: :india,
      input: Recognition.TurnDetection,
      controls: [:finite_input, :force_end_turn]
    }
  end

  def variant(_), do: nil
end

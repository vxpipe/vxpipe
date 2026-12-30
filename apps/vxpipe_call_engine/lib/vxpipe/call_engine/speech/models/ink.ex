defmodule Vxpipe.CallEngine.Speech.Models.Ink do
  @moduledoc "Ink turn recognition with automatic detection or ordered Preview hints."
  alias Vxpipe.CallEngine.Speech.Recognition

  @controls [:finite_input, :eager_end, :resume]

  def variant(:v2) do
    %Recognition{
      name: "Ink 2",
      languages: [],
      max_hints: 0,
      detected: ~w(en fr hi ja es),
      controls: @controls
    }
  end

  def variant(:preview) do
    %Recognition{
      name: "Ink Preview",
      max_hints: 6,
      controls: @controls,
      languages:
        ~w(ar bn bg zh yue cs da nl en fi fr ka de el gu he hi hu id it ja kn ko ms ml mr no or pl pt pa ro ru sk es sv tl ta te th tr uk ur vi)
    }
  end

  def variant(_), do: nil
end

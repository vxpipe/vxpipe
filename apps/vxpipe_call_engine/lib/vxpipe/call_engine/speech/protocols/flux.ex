defmodule Vxpipe.CallEngine.Speech.Protocols.Flux do
  @moduledoc "The acknowledged, sequenced Flux stream."
  def features do
    %{
      readiness: :provider_acknowledged,
      endpointing: :provider_semantic,
      encodings: [:linear16, :opus],
      controls: [:force_end_turn, :eager_end, :resume],
      boundary: :forced,
      max_hints: :all
    }
  end
end

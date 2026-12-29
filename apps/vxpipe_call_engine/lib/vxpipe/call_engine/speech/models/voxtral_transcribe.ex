defmodule Vxpipe.CallEngine.Speech.Models.VoxtralTranscribe do
  @moduledoc "Voxtral Mini Realtime with a single optional language and resumable turns."
  alias Vxpipe.CallEngine.Speech.Recognition

  def variant(:mini_3) do
    %Recognition{
      name: "Voxtral Mini Transcribe Realtime 3 (preview)",
      languages: ~w(en fr),
      max_hints: 1,
      input: __MODULE__,
      controls: [:finite_input, :eager_end, :resume]
    }
  end

  def variant(_), do: nil

  def selection(offer, selection) do
    with {:ok, options} <- Recognition.selection(offer, selection),
         {codes, settings} <- Keyword.pop(options, :languages),
         true <- Recognition.valid_hints?(offer.rules, codes) do
      {:ok, Keyword.put(settings, :language, List.first(codes))}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def public_options(offer, options) do
    with {:ok, settings} <-
           Keyword.validate(options,
             model: offer.id,
             sample_rate: 16_000,
             encoding: :linear16,
             language: nil
           ),
         true <-
           is_nil(settings[:language]) or
             Recognition.valid_hints?(offer.rules, [settings[:language]]) do
      {:ok, Map.new(settings)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end
end

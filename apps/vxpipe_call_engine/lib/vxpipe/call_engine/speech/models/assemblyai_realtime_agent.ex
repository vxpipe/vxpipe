defmodule Vxpipe.CallEngine.Speech.Models.AssemblyAIRealtimeAgent do
  @moduledoc "Realtime Agent recognition with ordered hints and semantic endpoint evidence."
  alias Vxpipe.CallEngine.Speech.Recognition
  alias Vxpipe.CallEngine.Speech.Recognition.TurnDetection

  def variant(:v3_7) do
    %Recognition{
      name: "AssemblyAI Realtime Agent",
      languages:
        ~w(af ar yue ca da nl en et fi fr gl de he hi it ja ko zh mr no nn fa pt ro ru es sv tr ur vi xh zu),
      max_hints: :all,
      preference: :mandarin,
      input: __MODULE__,
      controls: [:finite_input, :force_end_turn]
    }
  end

  def variant(_), do: nil

  def selection(offer, selection) do
    with {:ok, options} <- Recognition.selection(offer, selection) do
      {codes, base} = Keyword.pop(options, :languages)
      {:ok, [language_codes: codes, mode: TurnDetection.mode(selection.vad)] ++ base}
    end
  end

  def public_options(offer, options) do
    with {:ok, settings} <-
           Keyword.validate(options,
             model: offer.id,
             sample_rate: 16_000,
             encoding: :linear16,
             language_codes: [],
             mode: :automatic
           ),
         true <- Recognition.valid_hints?(offer.rules, settings[:language_codes]),
         true <-
           TurnDetection.allowed_mode?(settings[:mode], :force_end_turn in offer.rules.controls) do
      {:ok, Map.new(settings)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end
end

defmodule Vxpipe.CallEngine.Speech.Recognition.TurnDetection do
  @moduledoc "Single-language recognition whose endpoint mode follows the local VAD setting."
  alias Vxpipe.CallEngine.Speech.Recognition

  @invalid {:error, :invalid_configuration}

  def selection(offer, selection) do
    with {:ok, options} <- Recognition.selection(offer, selection),
         {codes, base} <- Keyword.pop(options, :languages),
         true <- Recognition.valid_hints?(offer.rules, codes) do
      {:ok, [language: List.first(codes), turn_detection: mode(selection.vad)] ++ base}
    else
      _ -> @invalid
    end
  end

  def public_options(offer, options) do
    with {:ok, settings} <-
           Keyword.validate(options,
             model: offer.id,
             sample_rate: 16_000,
             encoding: :linear16,
             language: nil,
             turn_detection: :automatic
           ),
         true <-
           is_nil(settings[:language]) or
             Recognition.valid_hints?(offer.rules, [settings[:language]]),
         true <- allowed_mode?(settings[:turn_detection], :force_end_turn in offer.rules.controls) do
      {:ok, Map.new(settings)}
    else
      _ -> @invalid
    end
  end

  def mode(true), do: :manual
  def mode(false), do: :automatic

  def allowed_mode?(:automatic, _force?), do: true
  def allowed_mode?(:manual, force?), do: force?
  def allowed_mode?(_, _), do: false

  def configure(offer, options) do
    with {:ok, public} <- Recognition.validate(offer, options) do
      case public.turn_detection do
        :manual -> Recognition.describe(offer, public, endpointing: :local_gap)
        :automatic -> Recognition.describe(offer, public, without: [:force_end_turn])
      end
    end
  end
end

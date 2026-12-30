defmodule Vxpipe.CallEngine.Speech.Recognition.Automatic do
  @moduledoc "Recognition with no language parameter in the low-level settings."
  alias Vxpipe.CallEngine.Speech.Recognition

  def selection(offer, selection) do
    with {:ok, options} <- Recognition.selection(offer, selection),
         {[], settings} <- Keyword.pop(options, :languages) do
      {:ok, settings}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def public_options(offer, options) do
    with {:ok, settings} <-
           Keyword.validate(options, model: offer.id, sample_rate: 16_000, encoding: :linear16) do
      {:ok, Map.new(settings)}
    end
  end
end

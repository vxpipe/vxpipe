defmodule Vxpipe.CallEngine.Speech.Models.MorseOptions do
  @moduledoc "Signal and timing controls shared by the adjustable Morse encoder and decoder."
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.Offering

  def selection(_offer, selection) do
    if CapabilitySelection.languages(selection) == [],
      do: Offering.normalize(selection.options, Config.option_keys()),
      else: {:error, :invalid_configuration}
  end

  def public_options(offer, options) do
    with {id, options} when id == offer.id <- Keyword.pop(options, :model, offer.id),
         true <- Keyword.keys(options) -- Config.option_keys() == [],
         options = with_rate(offer.rules, options),
         {:ok, config} <- Config.new(options) do
      {:ok,
       %{
         model: id,
         encoding: :linear16,
         sample_rate: config.sample_rate,
         config: config,
         options: options
       }}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  # Preserve omitted settings unless this offering selects a different rate.
  defp with_rate(%{sample_rate: rate}, options) do
    if rate == Config.default_sample_rate(),
      do: options,
      else: Keyword.put_new(options, :sample_rate, rate)
  end

  defp with_rate(_, options), do: options
end

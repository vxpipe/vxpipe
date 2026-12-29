defmodule Vxpipe.CallEngine.Speech.Models.MorseSTT do
  @moduledoc "Local adjustable Morse decoding and the fixed hosted V1 recognition profile."
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{Offering, Recognition}

  def silence_seconds(:v1), do: 0.84

  def variant(:local) do
    %Recognition{
      name: "Morse",
      languages: [],
      max_hints: 0,
      input: __MODULE__,
      sample_rates: Config.sample_rates(),
      controls: [:finite_input]
    }
  end

  def variant(:v1) do
    %Recognition{
      name: "MorseCodeApiSTT",
      languages: [],
      max_hints: 0,
      input: Recognition.Automatic,
      controls: []
    }
  end

  def variant(_), do: nil

  def selection(_offer, selection) do
    if CapabilitySelection.languages(selection) == [],
      do: Offering.normalize(selection.options, Config.option_keys()),
      else: {:error, :invalid_configuration}
  end

  def public_options(offer, options) do
    with {id, options} when id == offer.id <- Keyword.pop(options, :model, offer.id),
         true <- Keyword.keys(options) -- Config.option_keys() == [],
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
end

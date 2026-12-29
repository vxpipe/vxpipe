defmodule Vxpipe.CallEngine.Speech.TwoWay.Delegation do
  @moduledoc "Settings for a voice session that delegates reasoning to a backend model."
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.Offering

  def valid?(%{reasoning: :delegated} = rules, entry) do
    rules.controls == ["provider"] and rules.languages == [] and
      Offering.implements?(entry.model, valid_backend?: 2) and
      entry.model.valid_backend?(entry.variant, rules.backend_default)
  end

  def valid?(rules, _entry), do: is_nil(rules.backend_default)

  def selection_options(offer, selection) do
    with [] <- CapabilitySelection.languages(selection),
         {:ok, options} <- Offering.normalize(selection.options, [:voice, :backend_model]),
         {:ok, public} <- validate(offer, [model: offer.id] ++ options) do
      {:ok, [model: public.model, voice: public.voice, backend_model: public.backend_model]}
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def validate(offer, options) do
    rules = offer.rules

    with true <- Offering.keywords?(options),
         {:ok, opts} <-
           Keyword.validate(options,
             model: offer.id,
             voice: rules.voice_default,
             backend_model: rules.backend_default,
             input_sample_rate: rules.input_rate,
             output_sample_rate: rules.output_rate
           ),
         true <- opts[:model] == offer.id,
         true <-
           opts[:input_sample_rate] === rules.input_rate and
             opts[:output_sample_rate] === rules.output_rate,
         true <- offer.model.valid_voice?(offer.variant, opts[:voice]),
         true <- offer.model.valid_backend?(offer.variant, opts[:backend_model]) do
      {:ok, offer.protocol.public_settings(offer, Map.new(opts))}
    else
      _ -> {:error, :invalid_configuration}
    end
  end
end

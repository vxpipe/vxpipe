defmodule Vxpipe.CallEngine.Speech.TwoWay.Local do
  @moduledoc "Two-way signal sessions with local measurements and no credentials or voice catalog."
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Offering, TwoWay}
  alias Vxpipe.CallEngine.Speech.TwoWay.Profile

  @invalid {:error, :invalid_configuration}

  def protocol?(%{
        capability: :sts,
        session: session,
        profile: %Profile{readiness: :initialized, provenance: :locally_measured} = profile,
        transport: :local,
        auth: %LocalBinding{},
        sample_rates: rates
      }) do
    valid_rates?(profile, rates) and profile.reasoning == :native and
      mode?(profile.shape, profile.timing, profile.response_start) and
      TwoWay.output?(profile.shape, profile.settlement, profile.barge_in, profile.hold) and
      Profile.supported?(profile, session)
  end

  def protocol?(_), do: false

  @doc false
  def mode?(:turns, :untimed_control, :absent), do: true
  def mode?(:continuous, :local_word, :required), do: true
  def mode?(_, _, _), do: false

  def valid_rates?(limits, rates) do
    Offering.valid_rates?(rates) and limits.input_rate in rates and
      limits.input_rate === limits.output_rate
  end

  def narrow(rules, options, entry) do
    with true <- Keyword.keys(options) -- [:sample_rates, :controls] == [],
         result = struct!(rules, options),
         true <- valid_rates?(result, result.sample_rates),
         true <- Offering.subset?(result.sample_rates, rules.sample_rates),
         true <-
           Offering.subset?(result.controls, rules.controls) and "provider" in result.controls,
         true <- Offering.implements?(entry.model, selection_keys: 1, settings: 2) do
      {:ok, result}
    else
      _ -> @invalid
    end
  end

  def selection_options(offer, selection) do
    with [] <- CapabilitySelection.languages(selection),
         {:ok, options} <-
           Offering.normalize(selection.options, offer.model.selection_keys(offer.variant)),
         {:ok, _settings} <- validate(offer, options) do
      {:ok, options}
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def validate(offer, options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- offer.model.settings(offer, options),
         true <- public.sample_rate in offer.rules.sample_rates do
      {:ok, public}
    else
      _ -> @invalid
    end
  end
end

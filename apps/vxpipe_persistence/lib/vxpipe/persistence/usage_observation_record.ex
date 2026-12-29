defmodule Vxpipe.Persistence.UsageObservationRecord do
  @moduledoc false

  alias Vxpipe.CallEngine.Usage.Observation
  alias Vxpipe.Persistence.UsageValueCodec

  @spec attributes(pos_integer() | String.t(), Observation.t()) :: map()
  def attributes(call_id, %Observation{} = observation) do
    %{
      public_id: observation.id,
      call_id: call_id,
      attempt_id: observation.attempt_id,
      capability: observation.capability,
      delivery_id: observation.delivery_id,
      source_sequence: observation.source_sequence,
      provider: provider_evidence(observation),
      attribution: UsageValueCodec.encode_attribution(observation.attribution),
      measurement: UsageValueCodec.encode_measurement(observation.measurement),
      outcome: observation.outcome,
      observed_at: observation.observed_at
    }
  end

  # Store the flag with the observation's provider evidence, outside the provider
  # identity used for grouping amounts and deriving stable public IDs.
  defp provider_evidence(observation) do
    provider = UsageValueCodec.encode_provider(observation.provider)

    if observation.request_id_conflict?,
      do: Map.put(provider, "request_id_conflict", true),
      else: provider
  end

  @spec decode(struct(), String.t(), String.t()) ::
          {:ok, Observation.t()} | {:error, :invalid_usage_observation}
  def decode(stored, tenant_key, call_id) do
    with {:ok, capability} <- UsageValueCodec.capability(stored.capability),
         {:ok, provider} <- UsageValueCodec.decode_provider(stored.provider),
         {:ok, attribution} <- UsageValueCodec.decode_attribution(stored.attribution),
         {:ok, measurement} <- UsageValueCodec.decode_measurement(stored.measurement),
         {:ok, outcome} <- UsageValueCodec.outcome(stored.outcome),
         {:ok, observation} <-
           Observation.new(
             id: stored.public_id,
             tenant_id: tenant_key,
             call_id: call_id,
             attempt_id: stored.attempt_id,
             capability: capability,
             delivery_id: stored.delivery_id,
             source_sequence: stored.source_sequence,
             provider: provider,
             request_id_conflict?: Map.get(stored.provider, "request_id_conflict", false),
             attribution: attribution,
             measurement: measurement,
             outcome: outcome,
             observed_at: stored.observed_at
           ) do
      {:ok, observation}
    else
      _invalid -> {:error, :invalid_usage_observation}
    end
  end
end

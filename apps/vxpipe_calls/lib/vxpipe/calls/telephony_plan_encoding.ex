defmodule Vxpipe.Calls.TelephonyPlanEncoding do
  @moduledoc "Keeps stored plan bytes and their digests compatible as new fields are introduced."

  alias Vxpipe.CallEngine.Flow.{CapabilitySelection, ConnectionIntent, DataRequest}
  alias Vxpipe.CallEngine.ResolvedCallPlan.Capabilities
  alias Vxpipe.CallEngine.Telephony.ServiceReference

  def encode(plan) do
    plan
    |> map_references(&wire_reference/1, &wire_capabilities/1)
    |> map_requests(&wire_settings/1)
    |> omit_empty_requests()
    |> omit_ordinary_call()
    |> omit_unset(:origin)
    |> omit_unset(:phone_handler)
    |> omit_unset(:transcript_policy)
    |> omit_unset(:transcript_sources)
    |> :erlang.term_to_binary([:deterministic])
  end

  def upgrade(plan),
    do:
      plan
      |> map_references(&upgrade_reference/1, &upgrade_capabilities/1)
      |> Map.put_new(:data_requests, %{})
      |> map_requests(&Map.put_new(&1, :retry_mode, :agent))
      |> Map.put_new(:diagnostic, false)
      |> Map.put_new(:origin, nil)
      |> Map.put_new(:phone_handler, nil)
      |> Map.put_new(:transcript_policy, nil)
      |> Map.put_new(:transcript_sources, nil)

  # Historical writers omitted both fields. Explicit nulls and partial pins
  # must never downgrade a stored call to legacy behavior.
  def transcript_encoding?(%{
        transcript_policy: :selected,
        transcript_sources: %Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources{}
      }),
      do: true

  def transcript_encoding?(plan),
    do: not Map.has_key?(plan, :transcript_policy) and not Map.has_key?(plan, :transcript_sources)

  defp omit_ordinary_call(%{diagnostic: false} = plan), do: Map.delete(plan, :diagnostic)
  defp omit_ordinary_call(plan), do: plan

  defp omit_empty_requests(%{data_requests: requests} = plan) when requests == %{},
    do: Map.delete(plan, :data_requests)

  defp omit_empty_requests(plan), do: plan

  # Older bindings stored no retry mode. Preserve their original bytes for
  # claim replay, and restore only that missing field before shape validation.
  defp map_requests(%{data_requests: requests} = plan, operation) when is_map(requests) do
    bindings =
      Map.new(requests, fn
        {key, %{settings: %DataRequest{} = settings} = binding} ->
          {key, %{binding | settings: operation.(settings)}}

        entry ->
          entry
      end)

    %{plan | data_requests: bindings}
  end

  defp map_requests(plan, _), do: plan

  defp wire_settings(settings) do
    if legacy_retry?(settings), do: Map.delete(settings, :retry_mode), else: settings
  end

  @doc false
  def legacy_retry?(%{retry_mode: :agent}), do: true
  def legacy_retry?(_), do: false

  # Historical digest migrations encode a partial plan with no participant bindings.
  defp map_references(%{participants: nil} = plan, _operation, _capabilities), do: plan

  defp map_references(plan, operation, capabilities) do
    participants =
      Map.new(plan.participants, fn {id, participant} ->
        {id,
         participant
         |> convert(:connection, operation)
         |> convert(:telephony_service, operation)
         |> convert(:capabilities, capabilities)}
      end)

    %{plan | participants: participants}
  end

  defp wire_capabilities(fields) do
    fields
    |> model_field(:llm, :model_inference)
    |> speech_providers(&CapabilitySelection.stored_provider/2)
  end

  defp upgrade_capabilities(fields) do
    fields
    |> model_field(:model_inference, :llm)
    |> speech_providers(&CapabilitySelection.current_provider/2)
  end

  defp speech_providers(%Capabilities{} = fields, operation) do
    Enum.reduce([:speech_to_text, :text_to_speech, :speech_to_speech], fields, fn kind, acc ->
      case Map.get(acc, kind) do
        %CapabilitySelection{kind: ^kind, provider: id} = selection ->
          Map.put(acc, kind, %{selection | provider: operation.(kind, id)})

        _ ->
          acc
      end
    end)
  end

  defp speech_providers(fields, _operation), do: fields

  defp model_field(%Capabilities{} = fields, from, to)
       when is_map_key(fields, from) and not is_map_key(fields, to) do
    binding =
      case Map.fetch!(fields, from) do
        %CapabilitySelection{kind: ^from} = selection -> %{selection | kind: to}
        value -> value
      end

    fields |> Map.delete(from) |> Map.put(to, binding)
  end

  defp model_field(fields, _from, _to), do: fields

  defp convert(participant, key, operation) do
    case Map.fetch(participant, key) do
      {:ok, value} -> Map.put(participant, key, operation.(value))
      :error -> participant
    end
  end

  @doc false
  def omit_unset(value, key) do
    if is_nil(Map.get(value, key)), do: Map.delete(value, key), else: value
  end

  defp wire_reference(%ConnectionIntent{} = intent),
    do: intent |> omit_unset(:ring_timeout_ms) |> wire_connection()

  defp wire_reference(
         %ServiceReference{connection_type: nil, configuration_revision: nil} = reference
       ),
       do: Map.drop(reference, [:connection_type, :configuration_revision])

  defp wire_reference(reference), do: reference

  defp wire_connection(%ConnectionIntent{connection_type: nil, sip_credential_id: nil} = intent),
    do: Map.drop(intent, [:connection_type, :sip_credential_id])

  defp wire_connection(%ConnectionIntent{sip_credential_id: nil} = intent),
    do: Map.delete(intent, :sip_credential_id)

  defp wire_connection(intent), do: intent

  # Other missing or extra fields remain invalid under the codec's exact shape check.
  defp upgrade_reference(%ConnectionIntent{} = intent),
    do:
      intent
      |> Map.put_new(:connection_type, nil)
      |> Map.put_new(:sip_credential_id, nil)
      |> Map.put_new(:ring_timeout_ms, nil)

  defp upgrade_reference(%{__struct__: ServiceReference} = reference)
       when not is_map_key(reference, :connection_type) and
              not is_map_key(reference, :configuration_revision),
       do: Map.merge(reference, %{connection_type: nil, configuration_revision: nil})

  defp upgrade_reference(reference), do: reference
end

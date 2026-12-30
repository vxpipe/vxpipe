defmodule Vxpipe.CallEngine.Readiness.ReportingInput do
  @moduledoc """
  A transfer must prepare the caller's media, even after a reporting gap.
  Once the track and connection graph are validated, only the retained
  reporting stream can be removed from the handoff's wait list.
  """

  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Media.Ingress
  alias Vxpipe.CallEngine.MediaPolicy.Snapshot
  alias Vxpipe.CallEngine.Readiness.Resource
  alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources

  def for_transfer(graph, %{source_flow_key: "__entry__"}, _deadline), do: graph

  def for_transfer(graph, %{connection_id: id, caller_participant_id: caller}, deadline) do
    captured = graph.inventory
    interval = Snapshot.interval(captured.candidate.snapshot, :speech_to_text, caller)

    with %TranscriptSources{caller: :human_stt, entry_caller: key} <-
           captured.binding.plan.transcript_sources,
         %{participant_id: ^caller} <- Map.get(captured.binding.plan.participants, key),
         %{
           admission: :main,
           participant_id: ^caller,
           speech_to_text: %{capability: capability, ingress: ingress}
         } <-
           Map.get(captured.binding.connections, id),
         %{resources: media} <- Map.get(graph.connections, id),
         %Resource{binding: ^id, policy_interval: ^interval} = provider <-
           resource(media, :speech_to_text, capability),
         %Resource{binding: ^id, policy_interval: ^interval} = input <-
           resource(media, :speech_to_text_ingress, ingress),
         {:ok, binding, input_status} <- Ingress.Readiness.input_status(input, provider, deadline),
         true <- optional?(binding.status, input_status, binding.reporting) do
      %{graph | resources: graph.resources -- [provider, input]}
    else
      _required -> graph
    end
  end

  def for_transfer(graph, _request, _deadline), do: graph

  # A live descriptor can become stale between candidate preparation
  # and track validation. Retry only this exact, confirmed retirement.
  def retired?(%Resource{kind: :speech_to_text, instance: pid} = provider, deadline) do
    match?(
      {:ok, %{reporting: :gap, retired_resource: ^provider}},
      SpeechToText.current_input_binding(pid, deadline - System.monotonic_time(:millisecond))
    )
  end

  def retired?(_, _deadline), do: false

  @doc false
  def optional?(provider, ingress, reporting) do
    (reporting == :active and provider == :ready and ingress == :ready) or
      (reporting == :gap and provider == :preparing and
         (ingress == :preparing or ingress == :ready))
  end

  defp resource(resources, kind, instance),
    do: Enum.find(resources, &(&1.kind == kind and &1.instance == instance))
end

defmodule Vxpipe.Calls.TestMemoryFlowPublications do
  @moduledoc false

  alias Vxpipe.Calls.{FlowPublication, PublishedFlow}

  def fetch(state, key, revision) do
    with {:ok, revisions} <- Map.fetch(state.flows, key),
         {:ok, stored} <- Map.fetch(revisions, revision) do
      events = Map.get(state.publications, key, [])
      current = List.first(events)
      live = if current, do: Map.fetch!(revisions, current.revision)
      {_, draft} = Enum.max_by(revisions, &elem(&1, 0))

      publication = %{
        version: current && current.version,
        event_id: current && current.version,
        revision: current && current.revision,
        transcript_policy: current && current.transcript_policy,
        transcript_sources: current && current.transcript_sources,
        unpublished_changes:
          FlowPublication.decide(
            draft.source,
            live && live.source,
            current,
            FlowPublication.current()
          ) != :unchanged,
        draft_saved_at: draft.inserted_at,
        history: Enum.map(Enum.take(events, 3), &Map.take(&1, [:version, :published_at]))
      }

      {:ok,
       %{
         stored
         | published_at: if(publication.revision == revision, do: current.published_at),
           publication: publication,
           routes: matching(Map.values(state.routes), key, revision),
           telephony_routes: matching(state.telephony_routes, key, revision)
       }}
    else
      :error -> {:error, :not_found}
    end
  end

  def published(state, key) do
    case Map.get(state.publications, key) do
      [live | _] -> fetch(state, key, live.revision)
      nil when is_map_key(state.flows, key) -> {:error, :flow_not_published}
      nil -> {:error, :not_found}
    end
  end

  def publish(state, key, revision, at, writer) do
    with {:ok, revisions} <- Map.fetch(state.flows, key),
         {:ok, draft} <- Map.fetch(revisions, revision) do
      events = Map.get(state.publications, key, [])
      current = List.first(events)
      live = if current, do: Map.fetch!(revisions, current.revision).source

      case FlowPublication.decide(draft.source, live, current, writer) do
        :unchanged ->
          {fetch(state, key, revision), state}

        {:error, _} = error ->
          {error, state}

        {:publish, pins} ->
          version = if current, do: current.version + 1, else: 1
          event = Map.merge(pins, %{revision: revision, version: version, published_at: at})

          next = %{
            state
            | publications: Map.put(state.publications, key, [event | events]),
              routes: Map.new(state.routes, fn {id, route} -> {id, stamp(route, key, event)} end),
              telephony_routes: Enum.map(state.telephony_routes, &stamp(&1, key, event))
          }

          {fetch(next, key, revision), next}
      end
    else
      :error -> {{:error, :not_found}, state}
    end
  end

  def current?(state, call) do
    with [event | _] <- Map.get(state.publications, {call.tenant_key, call.flow_id}),
         true <-
           PublishedFlow.current?(
             call.flow_revision,
             call.flow_publication_version,
             event.revision,
             event.version
           ) do
      PublishedFlow.verify_call(event, call) == :ok
    else
      _ -> false
    end
  end

  defp stamp(%{tenant_key: tenant, flow_id: id} = route, {tenant, id}, event) do
    live? = route.flow_revision == event.revision

    %{
      route
      | published_at: if(live?, do: event.published_at),
        flow_publication_version: if(live?, do: event.version)
    }
  end

  defp stamp(route, _, _), do: route

  defp matching(routes, {tenant, id}, revision) do
    routes
    |> Enum.filter(
      &(&1.tenant_key == tenant and &1.flow_id == id and &1.flow_revision == revision)
    )
    |> Enum.sort_by(& &1.participant_ref)
  end
end

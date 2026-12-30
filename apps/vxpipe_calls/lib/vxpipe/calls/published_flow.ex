defmodule Vxpipe.Calls.PublishedFlow do
  @moduledoc "Check the live publication selected for one new call before compilation and storage."

  alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources
  alias Vxpipe.Calls.{FlowPublication, FlowRevision, Repositories}

  def for_route(route, options) do
    with {:ok, repository} <- Repositories.fetch(options, :flow_repository),
         {:ok, revision} <-
           Repositories.call(repository, :fetch_published_revision, [
             route.tenant_key,
             route.flow_id
           ]),
         {:ok, _policy} <- policy(revision),
         true <- route.tenant_key == revision.tenant_key and route.flow_id == revision.flow_id,
         true <-
           current?(
             route.flow_revision,
             route.flow_publication_version,
             revision.revision,
             revision.publication.version
           ),
         true <- route in revision.routes or route in revision.telephony_routes do
      {:ok, revision}
    else
      false -> {:error, :flow_publication_changed}
      {:error, _} = error -> error
    end
  end

  def policy(%FlowRevision{
        revision: number,
        published_at: %DateTime{},
        publication: %{revision: number, version: version, event_id: event_id} = event
      })
      when is_integer(version) and version > 0 and is_integer(event_id) and event_id > 0,
      do: FlowPublication.policy(event)

  def policy(_), do: {:error, :invalid_publication}

  def expected_version(revision, options) do
    case Keyword.fetch(options, :expected_flow_publication_version) do
      :error ->
        :ok

      {:ok, expected} ->
        with %{revision: number, version: version} <- revision.publication,
             true <- current?(revision.revision, expected, number, version) do
          :ok
        else
          _ -> {:error, :flow_publication_changed}
        end
    end
  end

  @doc "A revision can go live more than once, even with the same timestamp."
  def current?(revision, version, live_revision, live_version) do
    is_integer(version) and version > 0 and version == live_version and revision == live_revision
  end

  def verify_call(event, %{
        tenant_key: tenant,
        flow_id: id,
        flow_revision: number,
        plan: %{tenant_id: tenant, flow_id: id, flow_revision: number} = plan
      }),
      do: verify(event, plan)

  def verify_call(_, _), do: {:error, :flow_publication_changed}

  def verify(
        %{transcript_policy: nil, transcript_sources: nil},
        %{transcript_policy: nil, transcript_sources: nil}
      ),
      do: :ok

  def verify(
        %{transcript_policy: "selected", transcript_sources: stored},
        %{transcript_policy: :selected, transcript_sources: %TranscriptSources{} = sources}
      ) do
    if FlowPublication.encode(sources) == stored, do: :ok, else: {:error, :invalid_publication}
  end

  def verify(_, _), do: {:error, :invalid_publication}
end

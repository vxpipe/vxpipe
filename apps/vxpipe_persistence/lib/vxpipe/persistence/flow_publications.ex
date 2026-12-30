defmodule Vxpipe.Persistence.FlowPublications do
  @moduledoc "One-statement publication status and bounded history for a tenant-checked flow."
  import Ecto.Query
  alias Vxpipe.Persistence.Schema.{Flow, FlowPublication, FlowRevision}
  alias Vxpipe.Calls.FlowPublication, as: Publication

  # Keep definite changes and identical legacy reads in SQL. When policies
  # matter, identical JSON still needs one copy of the source for comparison.
  defmacro comparison(draft, live, current, selected?) do
    quote do
      fragment(
        """
        CASE WHEN ? IS NULL OR ? IS NULL THEN 'true'::jsonb
             WHEN ? = ? THEN
               CASE WHEN ? IS NULL AND NOT ?::boolean THEN 'false'::jsonb
                    ELSE jsonb_build_array(?, NULL, ?, ?) END
             WHEN jsonb_path_exists(?, '$.defaults.capabilities \\? (exists(@.model_inference) || @.*.provider == "morse")')
               OR jsonb_path_exists(?, '$.participants.*.capabilities \\? (exists(@.model_inference) || @.*.provider == "morse")')
               OR jsonb_path_exists(?, '$.defaults.capabilities \\? (exists(@.model_inference) || @.*.provider == "morse")')
               OR jsonb_path_exists(?, '$.participants.*.capabilities \\? (exists(@.model_inference) || @.*.provider == "morse")')
             THEN jsonb_build_array(?, ?, ?, ?)
             ELSE 'true'::jsonb END
        """,
        unquote(live),
        unquote(current).id,
        unquote(draft),
        unquote(live),
        unquote(current).transcript_policy,
        unquote(selected?),
        unquote(draft),
        unquote(current).transcript_policy,
        unquote(current).transcript_sources,
        unquote(live),
        unquote(live),
        unquote(draft),
        unquote(draft),
        unquote(draft),
        unquote(live),
        unquote(current).transcript_policy,
        unquote(current).transcript_sources
      )
    end
  end

  def changed?(flag, _writer) when is_boolean(flag), do: flag

  def changed?([draft, live, policy, sources], writer) do
    event = %{transcript_policy: policy, transcript_sources: sources}
    Publication.decide(draft, live || draft, event, writer) != :unchanged
  end

  @doc "Called under the tenant publication lock, including for identical saved revisions."
  def decide(_repo, %{published_revision_id: nil, published_version: nil}, draft, writer),
    do: Publication.decide(draft, nil, nil, writer)

  def decide(
        repo,
        %{id: id, published_revision_id: live, published_version: version},
        draft,
        writer
      )
      when is_integer(live) and is_integer(version) do
    current =
      from(event in FlowPublication,
        join: revision in assoc(event, :flow_revision),
        where:
          event.flow_id == ^id and event.version == ^version and
            event.flow_revision_id == ^live and revision.flow_id == ^id,
        select: {revision.source, event}
      )

    case repo.one(current) do
      {source, event} -> Publication.decide(draft, source, event, writer)
      nil -> {:error, :invalid_publication}
    end
  end

  def decide(_, _, _, _), do: {:error, :invalid_publication}

  def read(repo, flow_id, writer \\ Publication.current()) do
    selected? = writer == :selected

    latest =
      from(r in FlowRevision,
        where: r.flow_id == ^flow_id,
        order_by: [desc: r.revision],
        limit: 1
      )

    rows =
      repo.all(
        from(s in Flow,
          join: draft in subquery(latest),
          on: draft.flow_id == s.id,
          left_join: live in FlowRevision,
          on: live.id == s.published_revision_id,
          left_join: current in FlowPublication,
          on:
            current.flow_id == s.id and current.version == s.published_version and
              current.flow_revision_id == live.id and live.flow_id == s.id,
          left_join: event in FlowPublication,
          on: event.flow_id == s.id and event.version <= s.published_version,
          where: s.id == ^flow_id,
          order_by: [desc: event.version],
          limit: 3,
          select:
            {s.published_version, live.revision,
             comparison(draft.source, live.source, current, ^selected?), draft.inserted_at,
             current.id, current.transcript_policy, current.transcript_sources, event.version,
             event.published_at}
        )
      )

    [{version, revision, changes, saved_at, event_id, policy, sources, _, _} | _] = rows

    %{
      version: version,
      revision: revision,
      event_id: event_id,
      transcript_policy: policy,
      transcript_sources: sources,
      unpublished_changes: changed?(changes, writer),
      draft_saved_at: saved_at,
      history:
        for(
          {_, _, _, _, _, _, _, number, date} <- rows,
          not is_nil(number),
          do: %{version: number, published_at: date}
        )
    }
  end
end

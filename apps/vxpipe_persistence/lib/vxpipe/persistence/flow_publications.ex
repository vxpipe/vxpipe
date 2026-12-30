defmodule Vxpipe.Persistence.FlowPublications do
  @moduledoc "One-statement publication status and bounded history for a tenant-checked flow."
  import Ecto.Query
  alias Vxpipe.Persistence.Schema.{Flow, FlowPublication, FlowRevision}
  alias Vxpipe.Calls.FlowModelFields

  # Keep the common case in PostgreSQL. Only return a pair when the two
  # definitions differ and their model fields need a structural comparison.
  defmacro comparison(draft, live) do
    quote do
      fragment(
        """
        CASE WHEN ? IS NULL THEN 'true'::jsonb
             WHEN ? = ? THEN 'false'::jsonb
             WHEN jsonb_path_exists(?, '$.defaults.capabilities \\? (exists(@.model_inference) || @.*.provider == "morse")')
               OR jsonb_path_exists(?, '$.participants.*.capabilities \\? (exists(@.model_inference) || @.*.provider == "morse")')
               OR jsonb_path_exists(?, '$.defaults.capabilities \\? (exists(@.model_inference) || @.*.provider == "morse")')
               OR jsonb_path_exists(?, '$.participants.*.capabilities \\? (exists(@.model_inference) || @.*.provider == "morse")')
             THEN jsonb_build_array(?, ?)
             ELSE 'true'::jsonb END
        """,
        unquote(live),
        unquote(draft),
        unquote(live),
        unquote(live),
        unquote(live),
        unquote(draft),
        unquote(draft),
        unquote(draft),
        unquote(live)
      )
    end
  end

  def changed?(flag) when is_boolean(flag), do: flag
  def changed?([draft, live]), do: FlowModelFields.project(draft) != FlowModelFields.project(live)

  def read(repo, flow_id) do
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
          left_join: event in FlowPublication,
          on: event.flow_id == s.id and event.version <= s.published_version,
          where: s.id == ^flow_id,
          order_by: [desc: event.version],
          limit: 3,
          select:
            {s.published_version, live.revision, comparison(draft.source, live.source),
             draft.inserted_at, event.version, event.published_at}
        )
      )

    [{version, revision, changes, saved_at, _, _} | _] = rows

    %{
      version: version,
      revision: revision,
      unpublished_changes: changed?(changes),
      draft_saved_at: saved_at,
      history:
        for(
          {_, _, _, _, number, date} <- rows,
          not is_nil(number),
          do: %{version: number, published_at: date}
        )
    }
  end
end

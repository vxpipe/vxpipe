defmodule Vxpipe.Persistence.Schema.FlowPublication do
  use Ecto.Schema

  schema "flow_publications" do
    field(:version, :integer)
    field(:transcript_policy, :string)
    field(:transcript_sources, :map)
    field(:agent_transcript_writer, :boolean, default: false)
    field(:published_at, :utc_datetime_usec)
    belongs_to(:flow, Vxpipe.Persistence.Schema.Flow)
    belongs_to(:flow_revision, Vxpipe.Persistence.Schema.FlowRevision)
  end

  def for_flow(flow, pins) do
    %__MODULE__{
      flow_id: flow.id,
      flow_revision_id: flow.published_revision_id,
      version: flow.published_version,
      published_at: flow.published_at,
      transcript_policy: pins.transcript_policy,
      transcript_sources: pins.transcript_sources,
      agent_transcript_writer: pins.transcript_policy == "selected"
    }
  end
end

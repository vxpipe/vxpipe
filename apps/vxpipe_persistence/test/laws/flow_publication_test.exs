defmodule Vxpipe.Persistence.FlowPublicationLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Persistence.Schema.{Flow, FlowPublication}
  @moduletag :laws

  # Snapshot the event built from the locked Flow after the live pointer changes.
  # Migration tests exercise PostgreSQL with inserts from older publishers.
  @flow %Flow{
    id: 1,
    published_revision_id: 3,
    published_version: 2,
    published_at: ~U[2026-12-31 00:00:00.000000Z]
  }
  @legacy %{transcript_policy: nil, transcript_sources: nil}
  @native %{"caller" => "human_stt", "outputs" => %{"a" => "sts", "b" => "sts"}}
  @mixed put_in(@native, ["outputs", "b"], "agent_stt")
  @events (for sources <- [@native, @mixed] do
             FlowPublication.for_flow(@flow, %{
               transcript_policy: "selected",
               transcript_sources: sources
             })
           end)
  @unchanged Enum.map(@events, & &1.transcript_sources) == [@native, @mixed]
  @selected Enum.all?(
              @events,
              &(&1.agent_transcript_writer and &1.transcript_policy == "selected")
            )
  @unmarked not FlowPublication.for_flow(@flow, @legacy).agent_transcript_writer
  @pinned Enum.all?(
            @events,
            &(&1.flow_id == 1 and &1.flow_revision_id == 3 and &1.version == 2 and
                &1.published_at == @flow.published_at)
          )

  laws "a publisher marks every selected version and keeps the chosen sources" do
    law(selected(), expects: @selected)
    law(sources(), expects: @unchanged)
    law(legacy(), expects: @unmarked)
    law(version(), expects: @pinned)
  end
end

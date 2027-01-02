defmodule Vxpipe.Persistence.ArchiveStoreLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Persistence.OutgoingLifecycleProjection

  @moduletag :laws

  # The first append and snapshots always take the lock. After ownership
  # validation, these facts still require a fresh lifecycle projection.
  laws "lifecycle changes cannot use a direct append" do
    law(close(), expects: OutgoingLifecycleProjection.required?(:archive_stream_closed))
    law(submit(), expects: OutgoingLifecycleProjection.required?(:outgoing_dial_submitted))
    law(answer(), expects: OutgoingLifecycleProjection.required?(:outgoing_call_answered))
    law(ended(), expects: OutgoingLifecycleProjection.required?(:outgoing_dial_ended))

    law(progress(),
      expects: not OutgoingLifecycleProjection.required?(:agent_output_delivery_progressed)
    )
  end
end

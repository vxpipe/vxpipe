defmodule Vxpipe.CallEngine.RoomAuthority.ClipUsageLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.RoomAuthority.UsageObservations
  @moduletag :laws

  # The room owns the pending permit and validates its tenant, participant
  # and activation separately. Provider request IDs are per window.
  @provider %{name: "speech", model: "buffered", integration_id: "agent"}
  @source %{
    call_id: "call",
    attempt_id: "attempt",
    service_interval_id: "service",
    provider: @provider
  }
  @event %{
    capability: :speech_to_text,
    call_id: "call",
    attempt_id: "attempt",
    attribution: %{service_interval_id: "service"},
    provider: Map.put(@provider, :request_id, "window")
  }
  @caller %{@event | provider: %{@provider | integration_id: "caller"}}
  @other %{@event | call_id: "other"}
  @later %{@event | attempt_id: "later"}
  @interval %{@event | attribution: %{service_interval_id: "next"}}

  laws "a retiring clip owns one call, service interval, attempt and provider selection" do
    law(window(), expects: UsageObservations.same_clip?(@event, @source))
    law(caller(), expects: not UsageObservations.same_clip?(@caller, @source))
    law(call(), expects: not UsageObservations.same_clip?(@other, @source))
    law(attempt(), expects: not UsageObservations.same_clip?(@later, @source))
    law(interval(), expects: not UsageObservations.same_clip?(@interval, @source))
  end
end

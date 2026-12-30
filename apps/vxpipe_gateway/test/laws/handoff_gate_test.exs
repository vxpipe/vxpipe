defmodule Vxpipe.Gateway.Media.HandoffGateLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Media.HandoffGate
  @moduletag :laws

  # Each integer models an exact authority, Entry activation and correlation tuple.
  laws "only the next generation of the same Entry can take a primary hold" do
    law(backup(), expects: HandoffGate.successor?(1, 1, 1, 2))
    law(other_entry(), expects: not HandoffGate.successor?(1, 2, 1, 2))
    law(ordinary(), expects: not HandoffGate.successor?(nil, nil, 1, 2))
    law(replayed(), expects: not HandoffGate.successor?(1, 1, 2, 2))
    law(stale(), expects: not HandoffGate.successor?(1, 1, 2, 1))
  end

  laws "only transient output states may retry before the handoff deadline" do
    law(busy(), expects: HandoffGate.retry?(:clearing, 9, 10))
    law(ready_later(), expects: HandoffGate.retry?(:output_not_ready, 9, 10))
    law(expired(), expects: not HandoffGate.retry?(:clearing, 10, 10))
    law(unrelated(), expects: not HandoffGate.retry?(:stale_handoff, 9, 10))
    law(failed_route(), expects: not HandoffGate.retry?(:output_unavailable, 9, 10))
  end

  # Positive integers model exact hold tokens. The transport test separately
  # checks the attachment, receiver and old and held epochs.
  laws "a pending source epoch needs an acknowledged hold" do
    law(owned_hold(), expects: HandoffGate.deferred_open?(1, 1, true))
    law(no_hold(), expects: not HandoffGate.deferred_open?(nil, nil, true))
    law(different_hold(), expects: not HandoffGate.deferred_open?(1, 2, true))
    law(no_receipt(), expects: not HandoffGate.deferred_open?(1, nil, false))
    law(stale_attachment(), expects: not HandoffGate.deferred_open?(1, 1, false))
  end
end

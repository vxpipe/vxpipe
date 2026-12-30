defmodule Vxpipe.CallEngine.Media.Ingress.Overflow do
  @moduledoc """
  Keeps overload retirement local to one accepted stream. Closing input
  or clearing the readiness binding cannot revive a retired generation.
  """

  alias Vxpipe.CallEngine.Media.Ingress.WaitGap

  def bind(:stop, _, _), do: :stop
  def bind(policy, nil, _), do: policy
  def bind({:retired, generation} = policy, generation, _), do: policy
  def bind(_, generation, interval), do: {:bound, generation, interval}

  def open?({:retired, _}, _, _), do: false

  def open?({:bound, generation, interval}, current, revision),
    do: current?(generation, interval, current, revision)

  def open?(_, _, _), do: true

  @doc false
  def current?(generation, interval, current, revision),
    do: generation == current and interval == revision

  def retire(state, generation) do
    # Keep credit for the single outstanding acknowledgement. The
    # recognizer and ingress both survive retirement of this stream.
    bytes =
      case state.in_flight do
        %{timing?: false, bytes: bytes} -> bytes
        _ -> 0
      end

    %{
      state
      | on_overflow: {:retired, generation},
        queue: :queue.new(),
        gap: WaitGap.discard_queued(state.in_flight),
        total_bytes: bytes,
        consecutive_overflows: 0
    }
  end
end

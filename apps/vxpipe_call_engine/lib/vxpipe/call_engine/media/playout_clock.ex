defmodule Vxpipe.CallEngine.Media.PlayoutClock do
  @moduledoc """
  Tracks the contiguous frames of one captured output to one native sink.

  Only the sink advances the shared position. The producer holds one credit
  at a time and reads the position before capturing the next nonempty frame.
  A restart, omission or replay invalidates the elapsed time for this clip.
  Regular playback has no clock and needs no additional messages.
  """

  @type t :: %__MODULE__{accepted: reference(), position: pos_integer()}
  @enforce_keys [:accepted, :position]
  defstruct @enforce_keys

  def new, do: %__MODULE__{accepted: :atomics.new(1, signed: true), position: 1}
  def next(%__MODULE__{} = clock), do: %{clock | position: clock.position + 1}

  def accept(nil, _starting?), do: :ok

  def accept(%__MODULE__{accepted: counter, position: position}, starting?) do
    previous = :atomics.get(counter, 1)
    value = if consecutive?(previous, position, starting?), do: position, else: -1
    :atomics.put(counter, 1, value)
  end

  # Even a single untracked frame would make the sink's elapsed time
  # ambiguous. Invalidate both clips without disturbing normal playback.
  def continue(nil, nil), do: :ok

  def continue(initial, frame) do
    if same_stream?(initial, frame) do
      accept(frame, false)
    else
      discard(initial)
      discard(frame)
    end
  end

  @doc false
  def same_stream?(%{accepted: id}, %{accepted: id}), do: true
  def same_stream?(_, _), do: false

  # Clearing without a turn-specific interruption does not acknowledge
  # playback. The same sink can begin another turn as soon as it returns.
  def cleared(%{playout_clock: clock}), do: discard(clock)
  def cleared(_), do: :ok

  defp discard(nil), do: :ok
  defp discard(%__MODULE__{accepted: counter}), do: :atomics.put(counter, 1, -1)

  def continuous?(%__MODULE__{accepted: counter, position: position}),
    do: :atomics.get(counter, 1) == position

  @doc false
  def consecutive?(previous, position, starting?),
    do: previous >= 0 and position == previous + 1 and starting? == (previous == 0)
end

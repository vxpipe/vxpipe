defmodule Vxpipe.CallEngine.Speech.ClipGrant do
  @moduledoc "The original listener and policy intervals for one agent output."
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Snapshot, SpeechToTextDemand}

  @derive {Inspect, only: [:deadline, :played_ms]}
  @enforce_keys [:ref, :origin, :deadline, :played_ms]
  defstruct @enforce_keys ++ [stream: nil]

  def new(origin, ms) do
    %__MODULE__{ref: make_ref(), origin: origin, deadline: now() + 5_000, played_ms: ms}
  end

  # A single writer (the output capability) seals the grant. The authority
  # and input owner see the shorter deadline even across delayed messages.
  def open(origin, ms, deadline) do
    stream = :atomics.new(2, signed: true)
    :atomics.put(stream, 1, deadline)

    %__MODULE__{
      ref: make_ref(),
      origin: origin,
      deadline: deadline,
      played_ms: ms,
      stream: stream
    }
  end

  def seal(%{stream: stream} = grant, bytes) do
    :atomics.put(stream, 1, min(deadline(grant), now() + 5_000))
    :atomics.put(stream, 2, div(bytes, 2))
  end

  def deadline(%{stream: nil, deadline: deadline}), do: deadline
  def deadline(%{stream: stream}), do: :atomics.get(stream, 1)

  def complete?(%{stream: nil}, samples), do: samples > 0
  def complete?(%{stream: stream}, samples), do: sealed_samples?(:atomics.get(stream, 2), samples)

  @doc false
  def sealed_samples?(sealed, accepted), do: accepted > 0 and accepted == sealed

  def valid?(%__MODULE__{origin: o} = grant, %Snapshot{} = snapshot) do
    now() < deadline(grant) and MapSet.member?(snapshot.present_participant_ids, o.listener) and
      SpeechToTextDemand.required?(snapshot, o.agent) and
      Effective.audio_route_permitted?(snapshot.effective, o.agent, o.listener) and
      same_intervals?(
        o,
        Snapshot.interval(snapshot, :audio_input, o.agent),
        Snapshot.interval(snapshot, :audio_output, o.listener),
        Snapshot.interval(snapshot, :speech_to_text, o.agent)
      )
  end

  def valid?(_, _), do: false

  @doc false
  def same_intervals?(
        %{audio_interval: a, listener_interval: l, transcript_interval: t},
        a,
        l,
        t
      ),
      do: true

  def same_intervals?(_, _, _, _), do: false

  defp now, do: System.monotonic_time(:millisecond)
end

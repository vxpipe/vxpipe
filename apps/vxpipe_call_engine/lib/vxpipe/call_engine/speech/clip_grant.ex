defmodule Vxpipe.CallEngine.Speech.ClipGrant do
  @moduledoc "The original listener and policy intervals for one agent output."
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Snapshot, SpeechToTextDemand}

  @derive {Inspect, only: [:deadline, :played_ms]}
  @enforce_keys [:ref, :origin, :deadline, :played_ms]
  defstruct @enforce_keys

  def new(origin, ms) do
    %__MODULE__{ref: make_ref(), origin: origin, deadline: now() + 5_000, played_ms: ms}
  end

  def valid?(%__MODULE__{origin: o, deadline: deadline}, %Snapshot{} = snapshot) do
    now() < deadline and MapSet.member?(snapshot.present_participant_ids, o.listener) and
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

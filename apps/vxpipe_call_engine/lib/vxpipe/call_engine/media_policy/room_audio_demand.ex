defmodule Vxpipe.CallEngine.MediaPolicy.RoomAudioDemand do
  @moduledoc "Sources needed by a permitted room route or a selected individual recording."

  alias Vxpipe.CallEngine.MediaPolicy.Effective
  alias Vxpipe.CallEngine.RoomRecording.Targets

  # A listener can subscribe up to mixer flush. Count eligible participants,
  # independent of the current subscriptions. Room tracks capture egress.
  def sources(present, effective, targets) do
    MapSet.filter(present, fn source ->
      routed? =
        Enum.any?(present, fn recipient ->
          source != recipient and Effective.audio_route_permitted?(effective, source, recipient)
        end)

      required?(routed?, effective.record_audio, Targets.selected?(targets, source))
    end)
  end

  @doc false
  def required?(routed?, permitted?, selected?), do: routed? or (permitted? and selected?)
end

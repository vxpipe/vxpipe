defmodule Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.PendingClip do
  @moduledoc """
  A retired output waiting for its place in spoken order. Its result,
  provider identifiers and call context must stay out of diagnostics.
  """
  @derive {Inspect, only: [:outcome]}
  @enforce_keys [:owner, :grant, :turn, :timer, :permit, :usage]
  defstruct @enforce_keys ++
              [
                status: :pending,
                reported?: false,
                outcome: nil,
                input_monitor: nil,
                segments: [],
                following: []
              ]
end

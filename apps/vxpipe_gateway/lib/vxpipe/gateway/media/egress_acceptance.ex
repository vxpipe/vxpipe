defmodule Vxpipe.Gateway.Media.EgressAcceptance do
  @moduledoc false

  alias Vxpipe.CallEngine.Media.EgressAcceptedFrame
  alias Vxpipe.CallEngine.Recording.EgressHandoff

  @spec record(
          nil | EgressHandoff.t(),
          map(),
          String.t(),
          binary(),
          EgressHandoff.playout() | nil
        ) :: :ok
  def record(handoff, current, connection_id, payload, playout \\ nil)
  def record(nil, _current, _connection_id, _payload, _playout), do: :ok

  def record(%EgressHandoff{} = handoff, current, connection_id, payload, playout)
      when is_map(current) and is_binary(connection_id) and is_binary(payload) do
    if recordable?(current) do
      frame = %EgressAcceptedFrame{
        tenant_id: current.tenant_id,
        room_id: current.room_id,
        incarnation_id: current.incarnation_id,
        source_participant_id: current.source_participant_id,
        connection_id: connection_id,
        source_frame: source_frame(current),
        sample_rate: Map.get(current, :sample_rate, handoff.format.sample_rate),
        channels: Map.get(current, :channels, handoff.format.channels),
        origin: Map.get(current, :origin, :participant),
        payload: payload
      }

      _outcome = EgressHandoff.offer(handoff, frame, playout)
    end

    :ok
  end

  # Both transports accept one 20 ms packet at a time. Their counts start
  # at zero even when the listener joined an existing run partway through.
  @doc false
  def source_frame(%{source_frame: {run, first}, played_frames: count}),
    do: {run, first + count}

  def source_frame(%{source_frame: {run, first}, played_packets: count}),
    do: {run, first + count}

  def source_frame(_current), do: nil

  # Private room assets are subject to the handoff's listener and permission
  # checks. Private participant audio (e.g. a transfer briefing) never leaves here.
  defp recordable?(%{audio_scope: :mixed}), do: false
  defp recordable?(%{audio_scope: :private, origin: :room}), do: true
  defp recordable?(%{audio_scope: :private}), do: false
  defp recordable?(_current), do: true
end

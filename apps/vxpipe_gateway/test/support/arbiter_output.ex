defmodule Vxpipe.Gateway.TestArbiterOutput do
  @moduledoc false

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Vxpipe.CallEngine.Media.AudioOutputFrame
  alias Vxpipe.Gateway.Media.OutputArbiter
  alias Vxpipe.Gateway.TestOpusEncoder
  alias Vxpipe.Gateway.WebRTC.AudioEgress

  def start_output(native_adapter \\ AudioEgress, overrides \\ []) do
    observer = self()

    overrides =
      Keyword.put_new(overrides, :room_format, %{
        sample_rate: 48_000,
        channels: 1,
        frame_samples: 960
      })

    native =
      start_supervised!(
        {AudioEgress,
         Keyword.merge(
           [
             tenant_id: "tenant",
             room_id: "room",
             incarnation_id: "incarnation",
             participant_id: "caller",
             connection_id: "connection",
             peer_connection: self(),
             track_id: "track",
             encoder: {TestOpusEncoder, [observer: self()]},
             send_rtp: fn _, _, packet ->
               send(observer, {:rtp, packet})
               :ok
             end,
             schedule: fn target, message, _ ->
               send(observer, {:pace, target, message})
               make_ref()
             end
           ],
           overrides
         )}
      )

    output =
      start_supervised!(
        {OutputArbiter,
         tenant_id: "tenant",
         room_id: "room",
         incarnation_id: "incarnation",
         participant_id: "caller",
         connection_id: "connection",
         native_output: native,
         native_adapter: native_adapter,
         room_format: Keyword.fetch!(overrides, :room_format),
         owner: self()}
      )

    {output, native}
  end

  def direct(turn) do
    %AudioOutputFrame{
      tenant_id: "tenant",
      room_id: "room",
      incarnation_id: "incarnation",
      participant_id: "agent",
      connection_id: "connection",
      command_id: "command",
      correlation_id: turn,
      codec: :linear16,
      sample_rate: 48_000,
      channels: 1,
      byte_order: :little,
      payload: :binary.copy(<<1, 0>>, 960),
      reply_to: self(),
      audio_scope: :private
    }
  end
end

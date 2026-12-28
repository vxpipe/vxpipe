defmodule Vxpipe.Gateway.Media.AudioOutputRecordingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Media.{AudioOutputFrame, OutputSink}
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Enforcer, Snapshot}
  alias Vxpipe.CallEngine.RoomMixer
  alias Vxpipe.Gateway.Media.EgressAcceptance
  alias Vxpipe.Gateway.Media.AudioOutput

  @identity [tenant_id: "tenant", room_id: "room", incarnation_id: "incarnation"]
  @origin -1_000

  setup context do
    observer = self()
    connection = "phone-#{System.unique_integer([:positive])}"
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @origin + Map.get(context, :start_ms, 100))
    now = fn -> :atomics.get(clock, 1) end
    token = make_ref()
    rate = Map.get(context, :rate, 48_000)
    format = %{sample_rate: rate, channels: 1, frame_samples: div(rate, 50)}

    mixer =
      start_supervised!(
        {RoomMixer,
         @identity ++
           Map.to_list(format) ++
           [
             recording_token: token,
             recording_caller: if(context[:room_track], do: :standalone),
             clock: now,
             clock_origin_ms: @origin,
             awaiting_opening_audio: true,
             register: false,
             maximum_buffered_timestamps: 8,
             maximum_sink_frames: 8
           ]}
      )

    set_recording(mixer, 0, true)

    {:ok, _} =
      RoomMixer.subscribe_recording(
        mixer,
        @identity ++
          [
            id: "agent",
            mode:
              if(context[:room_track], do: :room_track, else: {:individual_tracks, ["agent"]}),
            recording_token: token,
            subscriber: self()
          ]
      )

    output =
      start_supervised!(
        {AudioOutput,
         @identity ++
           [
             connection_id: connection,
             participant_id: "caller",
             owner: self(),
             room_format: format,
             clock: now,
             schedule: fn target, tick, delay -> send(observer, {:pace, target, tick, delay}) end,
             pipeline: Vxpipe.Gateway.TestAudioOutputPipeline,
             pipeline_supervisor: Vxpipe.Gateway.TestAudioOutputPipelineSupervisor,
             pipeline_options: [test_observer: self()]
           ]}
      )

    :ok = AudioOutput.start_pipeline(output)
    assert_receive {:test_audio_output_pipeline_started, id, _, ^output}
    send(output, {:vxpipe_audio_output_pipeline_ready, id})
    {:ok, handoff} = RoomMixer.open_recording_egress(mixer, connection)
    :ok = OutputSink.bind_recording(output, handoff)
    unless context[:opening], do: :ok = RoomMixer.complete_opening(mixer)

    %{
      clock: clock,
      now: now,
      mixer: mixer,
      token: token,
      output: output,
      id: id,
      format: format,
      connection: connection
    }
  end

  test "hangup at playback completion retains the entire confirmed phone frame", ctx do
    [pcm] = play(ctx, [42])
    tick = sent(ctx, 0, 20)
    confirm(ctx, tick, 20)
    completed(ctx, 20)
    assert Enum.map(tail(ctx), & &1.payload) == [pcm]
  end

  @tag room_track: true
  test "a mid-cue phone join records the same positions as a delayed second output", ctx do
    run = make_ref()
    packets = play(ctx, [8, 9], origin: :room, audio_scope: :private, source_frame: {run, 25})

    for index <- 0..1, do: confirm(ctx, sent(ctx, index, 20), 20)
    completed(ctx, 40)

    assert {:ok, other} = RoomMixer.open_recording_egress(ctx.mixer, "other")

    current =
      Map.new(
        @identity ++
          [
            source_participant_id: "agent",
            origin: :room,
            audio_scope: :private,
            source_frame: {run, 24}
          ]
      )

    for {pcm, count} <- Enum.with_index(packets, 1) do
      :ok = EgressAcceptance.record(other, Map.put(current, :played_packets, count), "other", pcm)
      :atomics.add(ctx.clock, 1, 20)
    end

    assert length(tail(ctx)) == 2
    assert Enum.map(tail(ctx), & &1.payload) == packets
    assert RoomMixer.stats(ctx.mixer).recording_egress_room_duplicate_frames == 2
  end

  @tag rate: 16_000, start_ms: 119
  test "the first frame after opening survives a late timer and an immediate clear", ctx do
    [first, last, _queued] = play(ctx, [11, 22, 33])
    tick = sent(ctx, 0, 20)
    confirm(ctx, tick, 21)
    tick = sent(ctx, 1, 19)
    clear = :gen_server.send_request(ctx.output, :vxpipe_audio_output_clear)
    confirm(ctx, tick, 19)
    assert {:reply, {:ok, 40}} = :gen_server.wait_response(clear, 1_000)

    frames = tail(ctx)
    assert Enum.map(frames, & &1.payload) == [first, last]
    assert Enum.map(frames, & &1.timestamp) == [119 * 16, 139 * 16]
    refute_received {:test_audio_output_pipeline_push, _, _}
  end

  test "recording permission cannot be restored retroactively while a frame plays", ctx do
    [_excluded, accepted] = play(ctx, [11, 22])
    tick = sent(ctx, 0, 20)
    set_recording(ctx.mixer, 1, false)
    set_recording(ctx.mixer, 2, true)
    confirm(ctx, tick, 20)
    tick = sent(ctx, 1, 20)
    confirm(ctx, tick, 20)
    completed(ctx, 40)
    assert Enum.map(tail(ctx), & &1.payload) == [accepted]
  end

  test "a late confirmation cannot move the next frame before permission resumed", ctx do
    set_recording(ctx.mixer, 1, false)
    [_excluded, accepted] = play(ctx, [11, 22])
    tick = sent(ctx, 0, 20)
    :atomics.add(ctx.clock, 1, 30)
    set_recording(ctx.mixer, 2, true)
    confirm(ctx, tick, 1)
    confirm(ctx, sent(ctx, 1, 20), 20)
    completed(ctx, 40)
    assert [%{payload: ^accepted, timestamp: timestamp}] = tail(ctx)
    assert timestamp == 131 * 48
  end

  test "a confirmation arriving after the mixer flushed its start counts as rejected", ctx do
    play(ctx, [11])
    tick = sent(ctx, 0, 20)
    :atomics.add(ctx.clock, 1, 300)
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 100 * 48)
    confirm(ctx, tick, 1)
    completed(ctx, 20)
    assert [] == tail(ctx)
    assert RoomMixer.stats(ctx.mixer).recording_egress_rejected_frames == 1
  end

  test "a delayed pace tick never backdates queued speech across a frozen hangup", ctx do
    [first, second] = play(ctx, [11, 22])
    tick = sent(ctx, 0, 20)
    cutoff = ctx.now.() + 25
    confirm(ctx, tick, 31)
    confirm(ctx, sent(ctx, 1, 9), 9)
    completed(ctx, 40)

    assert {:ok, %{"agent" => frames}} = RoomMixer.recording_tail(ctx.mixer, ctx.token, cutoff)
    assert Enum.map(frames, &byte_size(&1.payload)) == [byte_size(first)]
    assert Enum.map(frames, & &1.payload) == [first]
    assert Enum.map(tail(ctx), & &1.payload) == [first, second]
  end

  test "a frame dispatched while excluded stays excluded if recording resumes before delivery",
       ctx do
    set_recording(ctx.mixer, 1, false)
    [_excluded, accepted] = play(ctx, [11, 22])
    set_recording(ctx.mixer, 2, true)
    confirm(ctx, sent(ctx, 0, 20), 20)
    confirm(ctx, sent(ctx, 1, 20), 20)
    completed(ctx, 40)
    assert Enum.map(tail(ctx), & &1.payload) == [accepted]
  end

  @tag opening: true
  test "the first reply after the opening has its own playback interval", ctx do
    play(ctx, [1], origin: :room, audio_scope: :private)
    confirm(ctx, sent(ctx, 0, 20), 20)
    completed(ctx, 20)
    :atomics.add(ctx.clock, 1, 7)
    :ok = RoomMixer.complete_opening(ctx.mixer)

    [speech] = play(ctx, [2])
    confirm(ctx, sent(ctx, 1, 20), 20)
    completed(ctx, 20)
    assert [%{payload: ^speech, timestamp: timestamp}] = tail(ctx)
    assert timestamp == 127 * 48
  end

  test "a genuine pause in output is preserved", ctx do
    [first, last] = play(ctx, [11, 22])
    confirm(ctx, sent(ctx, 0, 20), 20)
    _ = :sys.get_state(ctx.output)
    :atomics.add(ctx.clock, 1, 200)
    confirm(ctx, sent(ctx, 1, 20), 20)
    completed(ctx, 40)

    assert [%{payload: ^first, timestamp: a}, %{payload: ^last, timestamp: b}] = tail(ctx)
    assert b - a == 220 * 48
  end

  test "consecutive room frames keep their cadence and a direct reply starts fresh", ctx do
    # OutputArbiter finishes each mix-minus frame as a separate turn.
    for {index, delay} <- [{0, 20}, {1, 19}] do
      play(ctx, [1], origin: :room, audio_scope: :mixed)
      :atomics.add(ctx.clock, 1, index)
      confirm(ctx, sent(ctx, index, delay), delay)
      completed(ctx, 20)
    end

    :atomics.add(ctx.clock, 1, 7)
    [speech] = play(ctx, [2])
    confirm(ctx, sent(ctx, 2, 20), 20)
    completed(ctx, 20)
    assert [%{payload: ^speech, timestamp: timestamp}] = tail(ctx)
    assert timestamp == 147 * 48
  end

  defp set_recording(mixer, revision, enabled) do
    policy = %Snapshot{
      revision: revision,
      present_participant_ids: MapSet.new(["caller", "agent"]),
      effective: %Effective{
        audio_routes: :unrestricted,
        transcript_routes: :unrestricted,
        record_audio: enabled,
        save_transcripts: true
      }
    }

    :ok = Enforcer.apply(mixer, policy, 1_000)
  end

  defp play(ctx, samples, options \\ []) do
    packets = Enum.map(samples, &:binary.copy(<<&1::little-16>>, ctx.format.frame_samples))

    frame =
      struct!(
        AudioOutputFrame,
        @identity ++
          options ++
          [
            participant_id: "agent",
            connection_id: ctx.connection,
            command_id: "command",
            correlation_id: "turn",
            codec: :linear16,
            sample_rate: ctx.format.sample_rate,
            channels: 1,
            byte_order: :little,
            payload: IO.iodata_to_binary(packets),
            reply_to: self()
          ]
      )

    :ok = OutputSink.push(ctx.output, frame)
    :ok = OutputSink.finish(ctx.output, "turn", self())
    packets
  end

  defp sent(%{id: id, output: output}, index, delay) do
    assert_receive {:test_audio_output_pipeline_push, ^id,
                    %{sequence_number: ^index, timestamp: timestamp}}

    send(output, {:vxpipe_audio_output_pipeline_sent, id, timestamp})
    assert_receive {:pace, ^output, tick, ^delay}
    tick
  end

  defp confirm(ctx, tick, elapsed) do
    :atomics.add(ctx.clock, 1, elapsed)
    send(ctx.output, tick)
  end

  defp completed(%{output: output}, duration) do
    assert_receive {:vxpipe_audio_playback, ^output, "turn", {:completed, ^duration}}
  end

  defp tail(ctx) do
    assert {:ok, %{"agent" => frames}} =
             RoomMixer.recording_tail(ctx.mixer, ctx.token, ctx.now.())

    frames
  end
end

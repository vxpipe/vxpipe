defmodule Vxpipe.Gateway.WebRTC.RoomPCMReuseTest do
  use ExUnit.Case, async: false

  alias ExWebRTC.RTPCodecParameters
  alias Vxpipe.CallEngine.ConnectionAttachment
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Enforcer, Snapshot}
  alias Vxpipe.CallEngine.ResolvedCallPlan.ToolVisibility
  alias Vxpipe.Gateway.Media.{PCMFrame, RoomAudioIngress}
  alias Vxpipe.Gateway.{TestOpusPackets, TestPCMSpeechIngress}

  alias Vxpipe.Gateway.WebRTC.{
    AudioFrame,
    AudioPipeline,
    ConnectionPeerSupervisor,
    IncomingAudio,
    OpusDecoder,
    SpeechInput
  }

  @track %{track_id: "mic", codec: :opus, sample_rate: 48_000, channels: 2}
  @decode {OpusDecoder, :decode, 2}
  @codec %RTPCodecParameters{
    payload_type: 111,
    mime_type: "audio/opus",
    clock_rate: 48_000,
    channels: 2
  }

  for rate <- [16_000, 48_000] do
    test "ordered speech and room audio at #{rate} Hz use one decode per packet" do
      state = connection(unquote(rate))
      trace = count_decodes()
      play(state, [1, 2, 3, 4], [1, 2, 3, 4])
      assert :trace.info(trace, @decode, :call_count) == {:call_count, 4}
    end
  end

  test "a reordered packet resumes from the room decoder's last matching state" do
    state = connection(16_000)
    trace = count_decodes()
    play(state, [1, 3, 2, 4, 5], [1, 2, 3, 4, 5])
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 9}
  end

  for {name, opts} <- [
        {"disabled", [enabled: false]},
        {"no source epoch", [epoch: nil]},
        {"different decoder rates", [room_rate: 48_000]}
      ] do
    test "#{name} keeps both decoders independent" do
      state = connection(16_000, unquote(opts))
      trace = count_decodes()
      play(state, [1, 2, 3], [1, 2, 3])
      assert :trace.info(trace, @decode, :call_count) == {:call_count, 6}
    end
  end

  test "a duplicate accepted by speech breaks the chain when the room discards it" do
    state = connection(16_000)
    trace = count_decodes()
    play(state, [1, 2, 2, 3, 4], [1, 2, 3, 4])
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 7}
  end

  test "common loss and RTP wrap do not break matching decode histories" do
    state = connection(16_000)
    trace = count_decodes()
    play(state, [1, 2, 3, 5], [1, 2, 3, 5], 65_533)
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 4}
  end

  test "speech refusal still advances history and keeps room admission independent" do
    state = connection(16_000, reject: 2)
    trace = count_decodes()
    play(state, [1, 2, 3], [1, 2, 3])
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 3}
  end

  test "a missed room submission falls back from the last shared PCM" do
    state = connection(16_000)
    trace = count_decodes()
    packets = packets(4)
    speech = OpusDecoder.Native.create(16_000)
    room = OpusDecoder.Native.create(16_000)
    submit(state, packets[1], speech)
    receive_room(packets[1], room, 16_000)
    submit(%{state | room_audio_ingress: nil}, packets[2], speech)
    for n <- [3, 4], do: submit(state, packets[n], speech)
    for n <- [3, 4], do: receive_room(packets[n], room, 16_000)
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 6}
  end

  test "an epoch change and a speech reset never replace a running room's history" do
    state = connection(16_000)
    trace = count_decodes()
    packets = packets(4)
    speech = OpusDecoder.Native.create(16_000)
    room = OpusDecoder.Native.create(16_000)
    submit(state, packets[1], speech)
    receive_room(packets[1], room, 16_000)
    state = %{state | source_epoch: make_ref()}
    submit(state, packets[2], speech)
    receive_room(packets[2], room, 16_000)
    assert {:ok, reset} = SpeechInput.reset(state.speech_input)
    state = %{state | speech_input: reset}
    fresh = OpusDecoder.Native.create(16_000)
    for n <- [3, 4], do: submit(state, packets[n], fresh)
    for n <- [3, 4], do: receive_room(packets[n], room, 16_000)
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 7}
  end

  test "recording permission alone skips decoding and late listeners start from a clean state" do
    state = connection(16_000)
    trace = count_decodes()
    packets = packets(4)
    speech = OpusDecoder.Native.create(16_000)
    room = OpusDecoder.Native.create(16_000)
    submit(state, packets[1], speech)
    first = receive_room(packets[1], room, 16_000)
    {:ok, %{pipeline_id: stale_id}} = GenServer.call(state.room_audio_ingress, :readiness_binding)

    idle = %{
      state.policy
      | revision: 2,
        room_audio_sources: MapSet.new(),
        present_participant_ids: MapSet.new(["caller"])
    }

    idle = put_in(idle.effective.record_audio, true)
    assert :ok = Enforcer.apply(state.room_audio_ingress, idle, 1_000)
    submit(state, packets[2], speech)

    joined = %{
      idle
      | revision: 3,
        room_audio_sources: MapSet.new(["caller"]),
        present_participant_ids: state.policy.present_participant_ids
    }

    assert :ok = Enforcer.apply(state.room_audio_ingress, joined, 1_000)

    stale =
      struct!(
        PCMFrame,
        Map.take(Map.from_struct(first), [
          :tenant_id,
          :room_id,
          :incarnation_id,
          :connection_id,
          :track_id,
          :timestamp,
          :sample_rate,
          :channels,
          :payload
        ])
        |> Map.put(:participant_id, "caller")
      )

    send(state.room_audio_ingress, {:vxpipe_audio_pipeline, stale_id, stale})
    for n <- [3, 4], do: submit(state, packets[n], speech)
    rejoined = OpusDecoder.Native.create(16_000)
    for n <- [3, 4], do: receive_room(packets[n], rejoined, 16_000)
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 6}
    refute_receive {:test_room_audio, _}
  end

  test "a new recording interval and fresh speech decoder can start sharing again" do
    state = connection(16_000)
    trace = count_decodes()
    packets = packets(4)
    speech = OpusDecoder.Native.create(16_000)
    room = OpusDecoder.Native.create(16_000)
    submit(state, packets[1], speech)
    receive_room(packets[1], room, 16_000)
    unrelated = put_in(%{state.policy | revision: 2}.effective.transcript_routes, %{})
    assert :ok = Enforcer.apply(state.room_audio_ingress, unrelated, 1_000)
    submit(state, packets[2], speech)
    receive_room(packets[2], room, 16_000)

    recording = %{
      unrelated
      | revision: 3,
        effective: %{unrelated.effective | record_audio: true, audio_routes: %{}}
    }

    assert :ok = Enforcer.apply(state.room_audio_ingress, recording, 1_000)
    assert {:ok, input} = SpeechInput.reset(state.speech_input)
    state = %{state | speech_input: input, source_epoch: make_ref()}
    speech = OpusDecoder.Native.create(16_000)
    room = OpusDecoder.Native.create(16_000)
    for n <- [3, 4], do: submit(state, packets[n], speech)

    for n <- [3, 4] do
      assert %{policy_revision: 3} = receive_room(packets[n], room, 16_000)
    end

    assert :trace.info(trace, @decode, :call_count) == {:call_count, 4}
  end

  test "short Opus packets keep room rechunking and sample timestamps" do
    state = connection(16_000)
    trace = count_decodes()
    packets = packets(4, 480)
    speech = OpusDecoder.Native.create(16_000)
    room = OpusDecoder.Native.create(16_000)
    for n <- 1..4, do: submit(state, packets[n], speech)

    for n <- [1, 3] do
      expected =
        OpusDecoder.Native.decode_packet(room, packets[n].payload) <>
          OpusDecoder.Native.decode_packet(room, packets[n + 1].payload)

      assert_receive {:test_room_audio, frame}, 2_000
      assert frame.timestamp == (n - 1) * 160
      assert frame.payload == expected
    end

    assert :trace.info(trace, @decode, :call_count) == {:call_count, 4}
  end

  test "a stereo packet uses the same mono downmix in both histories" do
    state = connection(48_000)
    trace = count_decodes()
    packets = packets(3)
    packets = put_in(packets[2].payload, hd(TestOpusPackets.encode(1, 960, 2)))
    speech = OpusDecoder.Native.create(48_000)
    room = OpusDecoder.Native.create(48_000)
    for n <- 1..3, do: submit(state, packets[n], speech)
    for n <- 1..3, do: receive_room(packets[n], room, 48_000)
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 3}
  end

  test "a caller cannot inject cached PCM directly into the current pipeline" do
    state = connection(16_000)
    assert {:ok, binding} = GenServer.call(state.room_audio_ingress, :readiness_binding)
    packet = packets(1)[1]

    {:ok, frame} =
      AudioFrame.from_rtp(state.session, state.connection_id, "mic", @codec, packet, 0)

    frame = %{frame | source_epoch: state.source_epoch}
    {:ok, speech} = OpusDecoder.new(16_000)
    {:ok, _pcm} = OpusDecoder.decode({:candidate, speech}, packet.payload)
    {window, 1} = OpusDecoder.offer(speech)
    offer = {window, 1, 16_000}
    supervisor = start_supervised!({Task.Supervisor, name: {:global, {__MODULE__, make_ref()}}})

    stranger =
      Task.Supervisor.async_nolink(supervisor, fn ->
        RoomAudioIngress.push(state.room_audio_ingress, frame, offer)
      end)

    assert {:error, :wrong_owner} = Task.await(stranger)
    assert {:error, :wrong_owner} = AudioPipeline.push(binding.pipeline_id, frame, offer)
    refute_receive {:test_room_audio, _}
  end

  test "an empty RTP payload is dropped before either decoder advances" do
    state = connection(16_000)
    trace = count_decodes()
    packets = packets(2)
    assert {:drop, _} = forward(state, %{packets[1] | payload: <<>>})
    play(state, [1, 2], [1, 2])
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 2}
  end

  test "a burst exceeding the window still produces every room frame" do
    state = connection(16_000, jitter: 500)
    trace = count_decodes()
    order = Enum.to_list(1..26)
    play(state, order, order)
    assert :trace.info(trace, @decode, :call_count) == {:call_count, 52}
  end

  defp count_decodes do
    trace = :trace.session_create(__MODULE__, self(), [])
    on_exit(fn -> :trace.session_destroy(trace) end)
    1 = :trace.function(trace, @decode, true, [:call_count])
    trace
  end

  defp play(state, arrival, room_order, offset \\ 0) do
    packets = packets(Enum.max(arrival), 960, offset)
    speech = OpusDecoder.Native.create(state.speech_input.output.sample_rate)
    room = OpusDecoder.Native.create(state.room_rate)
    for n <- arrival, do: submit(state, packets[n], speech)
    for n <- room_order, do: receive_room(packets[n], room, state.room_rate)
  end

  defp submit(state, packet, speech) do
    assert {:ok, _} = forward(state, packet)
    assert_receive {:speech_input, frame, result}
    expected = if packet.sequence_number == state.reject, do: {:error, :queue_full}, else: :ok
    assert result == expected
    assert frame.timestamp == div(packet.timestamp * frame.sample_rate, 48_000)
    assert frame.payload == OpusDecoder.Native.decode_packet(speech, packet.payload)
  end

  defp receive_room(packet, room, rate) do
    assert_receive {:test_room_audio, frame}, 2_000
    assert frame.timestamp == div(packet.timestamp * rate, 48_000)
    assert frame.sample_rate == rate
    assert byte_size(frame.payload) == div(rate, 50) * 2
    assert frame.payload == OpusDecoder.Native.decode_packet(room, packet.payload)
    frame
  end

  defp forward(state, packet) do
    IncomingAudio.forward_connection(@codec, "mic", packet, state,
      received_at: div(packet.timestamp, 48),
      source_epoch: state.source_epoch
    )
  end

  defp packets(count, samples \\ 960, offset \\ 0) do
    TestOpusPackets.encode(count, samples)
    |> Enum.with_index(1)
    |> Map.new(fn {payload, n} ->
      {n,
       %ExRTP.Packet{
         payload_type: 111,
         sequence_number: rem(offset + n, 65_536),
         timestamp: (n - 1) * samples,
         ssrc: 17,
         payload: payload
       }}
    end)
  end

  defp connection(rate, options \\ []) do
    id = "pcm-#{System.unique_integer([:positive])}"
    start_supervised!({ConnectionPeerSupervisor, connection_id: id})
    reject = Keyword.get(options, :reject)
    sink = start_supervised!({TestPCMSpeechIngress, {self(), reject}})
    room_rate = Keyword.get(options, :room_rate, rate)

    policy = %Snapshot{
      present_participant_ids: MapSet.new(["caller", "agent"]),
      room_audio_sources: MapSet.new(["caller"]),
      revision: 1,
      effective: %Effective{
        record_audio: false,
        audio_routes: :unrestricted,
        transcript_routes: :unrestricted,
        save_transcripts: false
      }
    }

    configuration = %{
      clock_origin_ms: 0,
      channels: 1,
      sample_rate: room_rate,
      frame_samples: div(room_rate, 50)
    }

    {:ok, ingress} =
      ConnectionPeerSupervisor.start_room_audio_ingress(
        id,
        %{configuration: configuration, observer: self(), snapshot: policy},
        [tenant_id: "tenant", room_id: "room", incarnation_id: "inc", participant_id: "caller"],
        engine: Vxpipe.Gateway.TestRoomAudioEngine,
        jitter_latency_ms: Keyword.get(options, :jitter, 100)
      )

    :ok = RoomAudioIngress.await_ready(ingress)
    :ok = RoomAudioIngress.prepare_track(ingress, @track)

    {:ok, _, input} =
      SpeechInput.configure(@track, %{codec: :linear16, sample_rate: rate, channels: 1})

    %{
      session: %Vxpipe.Gateway.Session.Snapshot{
        tenant_id: "tenant",
        room_id: "room",
        incarnation_id: "inc",
        participant_id: "caller",
        actor_id: "actor",
        session_id: id,
        expires_at: ~U[2030-01-01 00:00:00Z],
        tool_visibility: ToolVisibility.hidden()
      },
      connection_id: id,
      attachment: %ConnectionAttachment{
        room_monitor: make_ref(),
        media_ingress: sink,
        room_audio_input_mode: :enabled
      },
      speech_input: Map.put(input, :ingress, sink),
      room_audio_ingress: ingress,
      sts_input: nil,
      source_epoch: Keyword.get(options, :epoch, make_ref()),
      reuse_pcm?: Keyword.get(options, :enabled, true),
      room_rate: room_rate,
      policy: policy,
      reject: reject
    }
  end
end

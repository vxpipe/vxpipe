defmodule Vxpipe.CallEngine.RoomMixerOpeningRecordingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Media.{EgressAcceptedFrame, NormalizedFrame}
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Enforcer, Snapshot}
  alias Vxpipe.CallEngine.Recording.EgressHandoff
  alias Vxpipe.CallEngine.RoomMixer

  @identity %{
    tenant_id: "tenant-opening-rec",
    room_id: "room-opening-rec",
    incarnation_id: "incarnation-opening-rec"
  }

  test "tracks permitted room opening before gate while blocking early participant audio" do
    Process.put(:egress_clock_ms, 0)
    mixer = start_mixer(awaiting_opening_audio: true)
    :ok = apply_policy(mixer, 0, true, ["caller", "agent"])

    assert {:ok, room_sub} = subscribe_recording(mixer, "rec-room", :room_track)

    assert {:ok, individual_sub} =
             subscribe_recording(
               mixer,
               "rec-individual",
               {:individual_tracks, ["caller", "agent"]}
             )

    assert {:ok, caller_handoff} = RoomMixer.open_recording_egress(mixer, "conn-caller")
    assert {:ok, agent_handoff} = RoomMixer.open_recording_egress(mixer, "conn-agent")

    opening = encode([1_111, 1_111])
    early_caller = encode([9_991, 9_991])
    early_agent = encode([9_992, 9_992])

    # Eligible permitted room asset before gate release (opening greeting).
    assert :ok =
             EgressHandoff.offer(
               caller_handoff,
               egress("caller", "conn-caller", :room, opening)
             )

    # Early participant ingress and agent audio stay blocked.
    assert :ok =
             EgressHandoff.offer(
               caller_handoff,
               egress("caller", "conn-caller", :participant, early_caller)
             )

    assert :ok =
             EgressHandoff.offer(
               agent_handoff,
               egress("agent", "conn-agent", :participant, early_agent)
             )

    assert :ok = RoomMixer.push(mixer, ingress("caller", "conn-caller", 1, 0, early_caller))
    assert :ok = RoomMixer.push(mixer, ingress("agent", "conn-agent", 1, 0, early_agent))

    # Drain async recording-egress messages before flushing.
    _ = :sys.get_state(mixer)

    assert {:ok, %{delivered: 1}} = RoomMixer.flush_through(mixer, 0)

    # Room opening is externally observable on the room track.
    assert {:ok, [room_frame]} = RoomMixer.take(room_sub, 4)
    assert room_frame.mode == :room_track
    assert room_frame.source_participant_ids == ["__room__"]
    assert decode(room_frame.payload) == [1_111, 1_111]

    # No early participant audio leaks to individual tracks.
    assert {:ok, []} = RoomMixer.take(individual_sub, 4)

    # Release the gate: actual opening playout completed.
    Process.put(:egress_clock_ms, 40)
    assert :ok = RoomMixer.complete_opening(mixer)

    wait = encode([2_222, 2_222])
    caller = encode([3_333, 3_333])
    agent = encode([4_444, 4_444])
    reconnect = encode([5_555, 5_555])

    assert {:ok, reconnect_handoff} = RoomMixer.open_recording_egress(mixer, "conn-caller-1")

    assert :ok =
             EgressHandoff.offer(caller_handoff, egress("caller", "conn-caller", :room, wait))

    assert :ok = RoomMixer.push(mixer, ingress("caller", "conn-caller", 2, 320, caller))

    assert :ok =
             EgressHandoff.offer(
               agent_handoff,
               egress("agent", "conn-agent", :participant, agent)
             )

    assert :ok =
             EgressHandoff.offer(
               reconnect_handoff,
               egress("caller", "conn-caller-1", :participant, reconnect)
             )

    _ = :sys.get_state(mixer)
    assert {:ok, %{delivered: _}} = RoomMixer.flush_through(mixer, 400)

    assert {:ok, room_frames} = RoomMixer.take(room_sub, 4)
    assert Enum.any?(room_frames, &(decode(&1.payload) == [2_222, 2_222]))

    assert {:ok, individual_frames} = RoomMixer.take(individual_sub, 8)
    payloads = Enum.map(individual_frames, &decode(&1.payload))

    assert [3_333, 3_333] in payloads
    assert [4_444, 4_444] in payloads
    assert [5_555, 5_555] in payloads
    refute [9_991, 9_991] in payloads
    refute [9_992, 9_992] in payloads
    refute [1_111, 1_111] in payloads
  end

  test "pre-gate room assets still require static permission and live gate plus presence" do
    Process.put(:egress_clock_ms, 0)
    mixer = start_mixer(awaiting_opening_audio: true)
    :ok = apply_policy(mixer, 0, false, ["caller", "agent"])

    assert {:ok, room_sub} = subscribe_recording(mixer, "rec-room-denied", :room_track)
    assert {:ok, handoff} = RoomMixer.open_recording_egress(mixer, "conn-caller")

    # Live gate denies: effective record_audio is false, so the offer is ignored
    # at the static handoff gate and never reaches the mixer.
    assert :ignored =
             EgressHandoff.offer(
               handoff,
               egress("caller", "conn-caller", :room, encode([1_111, 1_111]))
             )

    _ = :sys.get_state(mixer)
    assert {:ok, %{delivered: 0}} = RoomMixer.flush_through(mixer, 0)
    assert {:ok, []} = RoomMixer.take(room_sub, 4)

    # Listener/source presence: permitted interval but unknown source is dropped
    # at the live mixer gate even though the static gate allows it.
    :ok = apply_policy(mixer, 1, true, ["caller", "agent"])
    Process.put(:egress_clock_ms, 40)
    assert {:ok, handoff2} = RoomMixer.open_recording_egress(mixer, "conn-ghost")

    assert :ok =
             EgressHandoff.offer(
               handoff2,
               egress("ghost", "conn-ghost", :room, encode([2_222, 2_222]))
             )

    _ = :sys.get_state(mixer)
    assert {:ok, %{delivered: 0}} = RoomMixer.flush_through(mixer, 400)
    assert {:ok, []} = RoomMixer.take(room_sub, 4)
  end

  test "phone and immediate egress share a slot at an opening between frame boundaries" do
    mixer = start_mixer(awaiting_opening_audio: true, clock: fn -> 119 end, frame_samples: 160)
    :ok = apply_policy(mixer, 0, true, ["agent"])
    {:ok, track} = subscribe_recording(mixer, "agent", {:individual_tracks, ["agent"]})
    :ok = RoomMixer.complete_opening(mixer)

    {:ok, early} = RoomMixer.open_recording_egress(mixer, "early")
    {:ok, phone} = RoomMixer.open_recording_egress(mixer, "phone")
    {:ok, web} = RoomMixer.open_recording_egress(mixer, "web")
    payload = :binary.copy(<<42, 0>>, 160)

    for {id, handoff, start} <- [{"early", early, 118}, {"phone", phone, 120}] do
      frame = egress("agent", id, :participant, payload)

      assert :ok =
               EgressHandoff.offer(
                 handoff,
                 frame,
                 {start, start, EgressHandoff.interval(handoff)}
               )
    end

    assert :ok = EgressHandoff.offer(web, egress("agent", "web", :participant, payload))
    assert {:ok, %{delivered: 1}} = RoomMixer.flush_through(mixer, 1_200)
    assert {:ok, [frame]} = RoomMixer.take(track, 4)
    assert frame.timestamp == 119 * 8
    assert frame.recording_selected_connection_id == "phone"
    assert frame.recording_duplicate_frames == 1
  end

  test "recording clips the actual start, even for an offer after a frozen cutoff" do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 101)

    mixer =
      start_mixer(
        awaiting_opening_audio: true,
        clock: fn -> :atomics.get(clock, 1) end,
        frame_samples: 160
      )

    :ok = apply_policy(mixer, 0, true, ["agent"])
    {:ok, track} = subscribe_recording(mixer, "agent", {:individual_tracks, ["agent"]})
    :ok = RoomMixer.complete_opening(mixer)
    {:ok, web} = RoomMixer.open_recording_egress(mixer, "web")
    :atomics.put(clock, 1, 120)
    payload = :binary.copy(<<42, 0>>, 160)
    assert :ok = EgressHandoff.offer(web, egress("agent", "web", :participant, payload))
    token = recording_token(mixer)
    assert {:ok, %{"agent" => []}} = RoomMixer.recording_tail(mixer, token, 119)
    assert {:ok, %{"agent" => [partial]}} = RoomMixer.recording_tail(mixer, token, 121)
    assert partial.payload == :binary.copy(<<42, 0>>, 8)
    assert partial.timestamp == 120 * 8
    assert {:ok, %{delivered: 1}} = RoomMixer.flush_through(mixer, 1_200)
    assert {:ok, [whole]} = RoomMixer.take(track, 1)
    assert whole.timestamp == partial.timestamp
    assert whole.payload == payload
  end

  test "one millisecond of send jitter does not add gaps to continuous immediate audio" do
    clock = :atomics.new(1, [])
    mixer = start_mixer(clock: fn -> :atomics.get(clock, 1) end, frame_samples: 160)
    :ok = apply_policy(mixer, 0, true, ["agent"])
    {:ok, _track} = subscribe_recording(mixer, "agent", {:individual_tracks, ["agent"]})
    {:ok, web} = RoomMixer.open_recording_egress(mixer, "web")

    for ms <- [120, 141, 162] do
      :atomics.put(clock, 1, ms)
      payload = :binary.copy(<<ms, 0>>, 160)
      assert :ok = EgressHandoff.offer(web, egress("agent", "web", :participant, payload))
    end

    token = recording_token(mixer)
    assert {:ok, %{"agent" => frames}} = RoomMixer.recording_tail(mixer, token, 190)
    assert Enum.map(frames, & &1.timestamp) == [120 * 8, 140 * 8, 160 * 8]
    assert {:ok, %{"agent" => [a, b]}} = RoomMixer.recording_tail(mixer, token, 161)
    assert a.payload == :binary.copy(<<120, 0>>, 160)
    assert b.payload == :binary.copy(<<141, 0>>, 160)
  end

  test "a later WebRTC send cannot shorten a fully confirmed phone copy at hangup" do
    clock = :atomics.new(1, [])
    mixer = start_mixer(clock: fn -> :atomics.get(clock, 1) end, frame_samples: 160)
    :ok = apply_policy(mixer, 0, true, ["agent"])
    {:ok, _track} = subscribe_recording(mixer, "agent", {:individual_tracks, ["agent"]})
    {:ok, web} = RoomMixer.open_recording_egress(mixer, "web")
    {:ok, phone} = RoomMixer.open_recording_egress(mixer, "phone")

    for {start, sent} <- [{121, 121}, {141, 160}] do
      :atomics.put(clock, 1, sent)
      payload = :binary.copy(<<start, 0>>, 160)
      :ok = EgressHandoff.offer(web, egress("agent", "web", :participant, payload))
      playout = {start, start, EgressHandoff.interval(phone)}
      :ok = EgressHandoff.offer(phone, egress("agent", "phone", :participant, payload), playout)
    end

    assert {:ok, %{"agent" => frames}} =
             RoomMixer.recording_tail(mixer, recording_token(mixer), 161)

    assert Enum.map(frames, &byte_size(&1.payload)) == [320, 320]
    assert Enum.map(frames, & &1.recording_selected_connection_id) == ["web", "web"]
  end

  test "a permitted opening cue can be confirmed after the opening has finished" do
    mixer = start_mixer(awaiting_opening_audio: true, clock: fn -> 119 end, frame_samples: 160)
    :ok = apply_policy(mixer, 0, true, ["caller"])
    {:ok, track} = subscribe_recording(mixer, "room", :room_track)
    {:ok, phone} = RoomMixer.open_recording_egress(mixer, "phone")
    :ok = RoomMixer.complete_opening(mixer)
    payload = :binary.copy(<<42, 0>>, 160)
    frame = egress("caller", "phone", :room, payload)
    assert :ok = EgressHandoff.offer(phone, frame, {110, 110, EgressHandoff.interval(phone)})
    assert {:ok, %{delivered: 1}} = RoomMixer.flush_through(mixer, 1_200)
    assert {:ok, [cue]} = RoomMixer.take(track, 1)
    assert cue.timestamp == 110 * 8
    assert cue.payload == payload
  end

  test "an immediate reply does not inherit the room opening's timing" do
    clock = :atomics.new(1, [])

    mixer =
      start_mixer(
        awaiting_opening_audio: true,
        clock: fn -> :atomics.get(clock, 1) end,
        frame_samples: 160
      )

    :ok = apply_policy(mixer, 0, true, ["agent", "caller"])
    {:ok, _track} = subscribe_recording(mixer, "agent", {:individual_tracks, ["agent"]})
    {:ok, web} = RoomMixer.open_recording_egress(mixer, "web")
    :atomics.put(clock, 1, 120)
    :ok = EgressHandoff.offer(web, egress("caller", "web", :room, :binary.copy(<<1, 0>>, 160)))
    :atomics.put(clock, 1, 141)
    :ok = RoomMixer.complete_opening(mixer)

    :ok =
      EgressHandoff.offer(web, egress("agent", "web", :participant, :binary.copy(<<2, 0>>, 160)))

    assert {:ok, %{"agent" => [reply]}} =
             RoomMixer.recording_tail(mixer, recording_token(mixer), 161)

    assert reply.timestamp == 141 * 8
  end

  test "an excluded frame cannot set the clock for post-opening speech on the same connection" do
    clock = :atomics.new(1, [])

    mixer =
      start_mixer(
        awaiting_opening_audio: true,
        clock: fn -> :atomics.get(clock, 1) end,
        frame_samples: 160
      )

    :ok = apply_policy(mixer, 0, true, ["agent"])
    {:ok, _track} = subscribe_recording(mixer, "agent", {:individual_tracks, ["agent"]})
    {:ok, web} = RoomMixer.open_recording_egress(mixer, "web")
    :atomics.put(clock, 1, 98)

    :ok =
      EgressHandoff.offer(web, egress("agent", "web", :participant, :binary.copy(<<1, 0>>, 160)))

    assert RoomMixer.stats(mixer).recording_egress_buffered_timestamps == 0
    :atomics.put(clock, 1, 119)
    :ok = RoomMixer.complete_opening(mixer)
    :atomics.put(clock, 1, 137)
    payload = :binary.copy(<<2, 0>>, 160)
    :ok = EgressHandoff.offer(web, egress("agent", "web", :participant, payload))

    assert {:ok, %{"agent" => [reply]}} =
             RoomMixer.recording_tail(mixer, recording_token(mixer), 157)

    assert reply.timestamp == 137 * 8
    assert reply.payload == payload
  end

  test "a listener copy across the last flushed boundary cannot overlap recorded speech" do
    mixer = start_mixer(frame_samples: 160)
    :ok = apply_policy(mixer, 0, true, ["agent"])
    {:ok, _track} = subscribe_recording(mixer, "agent", {:individual_tracks, ["agent"]})
    {:ok, early} = RoomMixer.open_recording_egress(mixer, "early")
    {:ok, late} = RoomMixer.open_recording_egress(mixer, "late")
    payload = :binary.copy(<<42, 0>>, 160)

    :ok =
      EgressHandoff.offer(
        early,
        egress("agent", "early", :participant, payload),
        {119, 119, EgressHandoff.interval(early)}
      )

    assert {:ok, %{delivered: 1}} = RoomMixer.flush_through(mixer, 100 * 8)

    :ok =
      EgressHandoff.offer(
        late,
        egress("agent", "late", :participant, payload),
        {120, 120, EgressHandoff.interval(late)}
      )

    assert {:ok, %{"agent" => [only]}} =
             RoomMixer.recording_tail(mixer, recording_token(mixer), 450)

    assert only.timestamp == 119 * 8
    assert RoomMixer.stats(mixer).recording_egress_rejected_frames == 1
  end

  defp start_mixer(overrides) do
    base = [
      tenant_id: @identity.tenant_id,
      room_id: @identity.room_id,
      incarnation_id: @identity.incarnation_id,
      sample_rate: 8_000,
      channels: 1,
      frame_samples: 2,
      maximum_buffered_timestamps: 8,
      maximum_sink_frames: 8,
      recording_token: make_ref(),
      recording_caller: :standalone,
      clock: fn -> Process.get(:egress_clock_ms, 0) end,
      clock_origin_ms: 0,
      register: false
    ]

    start_supervised!({RoomMixer, Keyword.merge(base, overrides)})
  end

  defp apply_policy(mixer, revision, record_audio?, present) do
    snapshot = %Snapshot{
      revision: revision,
      present_participant_ids: MapSet.new(present),
      effective: %Effective{
        audio_routes: :unrestricted,
        transcript_routes: :unrestricted,
        record_audio: record_audio?,
        save_transcripts: true
      }
    }

    Enforcer.apply(mixer, snapshot, 1_000)
  end

  defp subscribe_recording(mixer, id, mode) do
    RoomMixer.subscribe_recording(mixer,
      id: id,
      tenant_id: @identity.tenant_id,
      room_id: @identity.room_id,
      incarnation_id: @identity.incarnation_id,
      recording_token: recording_token(mixer),
      mode: mode,
      subscriber: self()
    )
  end

  defp recording_token(mixer) do
    :sys.get_state(mixer).recording_token
  end

  defp ingress(source, connection_id, sequence, timestamp, payload) do
    struct!(NormalizedFrame, %{
      tenant_id: @identity.tenant_id,
      room_id: @identity.room_id,
      incarnation_id: @identity.incarnation_id,
      source_participant_id: source,
      connection_id: connection_id,
      track_id: "track-#{connection_id}",
      sequence_number: sequence,
      timestamp: timestamp,
      policy_revision: 0,
      sample_rate: 8_000,
      channels: 1,
      origin: :participant,
      payload: payload
    })
  end

  defp egress(source, connection_id, origin, payload) do
    %EgressAcceptedFrame{
      tenant_id: @identity.tenant_id,
      room_id: @identity.room_id,
      incarnation_id: @identity.incarnation_id,
      source_participant_id: source,
      connection_id: connection_id,
      sample_rate: 8_000,
      channels: 1,
      origin: origin,
      payload: payload
    }
  end

  defp encode(samples) do
    Enum.reduce(samples, <<>>, fn sample, payload ->
      <<payload::binary, sample::little-signed-16>>
    end)
  end

  defp decode(payload) do
    for <<sample::little-signed-16 <- payload>>, do: sample
  end
end

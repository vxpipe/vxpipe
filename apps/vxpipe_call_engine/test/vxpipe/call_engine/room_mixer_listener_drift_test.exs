defmodule Vxpipe.CallEngine.RoomMixerListenerDriftTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Media.EgressAcceptedFrame
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Enforcer, Snapshot}
  alias Vxpipe.CallEngine.Recording.EgressHandoff
  alias Vxpipe.CallEngine.RoomMixer

  @identity [tenant_id: "tenant", room_id: "room", incarnation_id: "incarnation"]
  @rate 16_000
  @samples div(@rate, 50)
  @start 121

  setup context do
    clock = :atomics.new(1, signed: true)
    token = make_ref()

    mixer =
      start_supervised!(
        {RoomMixer,
         @identity ++
           [
             recording_token: token,
             recording_caller: "caller",
             clock: fn -> :atomics.get(clock, 1) end,
             clock_origin_ms: 0,
             sample_rate: @rate,
             channels: 1,
             frame_samples: @samples,
             register: false,
             playout_delay_ms: 300,
             maximum_buffered_timestamps: 32,
             maximum_sink_frames: Map.get(context, :sink_capacity, 500),
             schedule: fn _, _, _ -> make_ref() end
           ]}
      )

    set_policy(mixer, 0, true)

    {:ok, track} =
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

    [phone, web] =
      if context[:web_first], do: ["second", "first"], else: ["first", "second"]

    outputs =
      Map.new(~w(first second), fn id ->
        {:ok, handoff} = RoomMixer.open_recording_egress(mixer, id, "caller")
        {id, handoff}
      end)

    phone = Map.fetch!(outputs, phone)
    web = Map.fetch!(outputs, web)
    %{mixer: mixer, clock: clock, token: token, phone: phone, web: web, track: track}
  end

  test "a web listener drifting a frame behind the phone records each source frame once", ctx do
    for {at, listener, n} <- offers(22) do
      offer(ctx, listener, at, n)
    end

    assert Enum.map(tail(ctx, 1_061), &:binary.first(&1.payload)) == Enum.to_list(1..22)
    assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 22
  end

  @tag web_first: true
  test "a cutoff at phone completion preserves the final frame when the web copy arrives first",
       ctx do
    for {at, listener, n} <- Enum.sort_by(offers(22), fn {at, id, _} -> {at, id == :phone} end) do
      offer(ctx, listener, at, n)
    end

    for cutoff <- 521..581 do
      bytes = min(22 * 20, cutoff - @start) * div(@rate, 1000) * 2
      expected = for i <- 1..22, into: <<>>, do: pcm(i)
      assert audio(ctx, cutoff) == binary_part(expected, 0, bytes)
    end
  end

  test "a later listener cannot duplicate audio that passed the 300 ms mixer delay", ctx do
    play_and_flush(ctx, 320, &Function.identity/1)
    expected = for i <- 1..320, into: <<>>, do: pcm(i)
    assert audio(ctx, 7_100) == expected
    stats = RoomMixer.stats(ctx.mixer)
    assert stats.recording_egress_agent_duplicate_frames == 320
    folded = Enum.sum_by(tail(ctx, 7_100), & &1.recording_duplicate_frames)
    assert stats.recording_egress_late_duplicate_frames > 0
    assert folded + stats.recording_egress_late_duplicate_frames == 320
  end

  test "consecutive silence is kept once per source frame as drift accumulates", ctx do
    play_and_flush(ctx, 64, fn _ -> 0 end)
    assert audio(ctx, 2_500) == :binary.copy(pcm(0), 64)
  end

  test "the first frame of another listener may be an intentional adjacent repeat", ctx do
    offer(ctx, :phone, 141, 5)
    offer(ctx, :web, 141, 5)
    assert audio(ctx, 200) == pcm(5) <> pcm(5)
  end

  test "a real pause breaks inferred alignment between two listeners", ctx do
    offer(ctx, :web, 121, 5)
    offer(ctx, :phone, 141, 5)
    offer(ctx, :phone, 161, 6)
    offer(ctx, :web, 162, 6)
    assert audio(ctx, 200) == pcm(5) <> pcm(6) <> pcm(6)
  end

  test "a late listener joining on a repeated frame does not extend the track", ctx do
    run = make_ref()
    offer(ctx, :phone, 141, 5, {run, 46})
    offer(ctx, :phone, 161, 5, {run, 47})
    offer(ctx, :web, 161, 5, {run, 47})

    assert audio(ctx, 200) == pcm(5) <> pcm(5)
    assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 1
  end

  test "a reattached listener can identify a copy already delivered to the writer", ctx do
    run = make_ref()
    offer(ctx, :phone, 141, 5, {run, 8})
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 7 * @samples)
    assert :ok = RoomMixer.revoke_recording_egress(ctx.mixer, ctx.web.connection_id)
    refute EgressHandoff.valid?(ctx.web)
    assert {:ok, fresh} = RoomMixer.open_recording_egress(ctx.mixer, ctx.web.connection_id)
    ctx = %{ctx | web: fresh}
    offer(ctx, :web, 460, 5, {run, 8})
    offer(ctx, :web, 480, 6, {run, 9})

    assert audio(ctx, 520) == pcm(5) <> pcm(6)
    assert Enum.map(tail(ctx, 520), & &1.timestamp) == [121 * 16, 480 * 16]
  end

  test "a new playback of the same sound starts fresh even at the previous cadence", ctx do
    run = make_ref()
    offer(ctx, :web, 121, 5, {run, 0})
    offer(ctx, :phone, 141, 5, {run, 0})
    offer(ctx, :phone, 161, 6, {run, 1})
    offer(ctx, :web, 161, 6, {make_ref(), 0})
    assert audio(ctx, 200) == pcm(5) <> pcm(6) <> pcm(6)
  end

  test "reopening permission does not reuse an old written position", ctx do
    run = make_ref()
    offer(ctx, :phone, 141, 5, {run, 8})
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 7 * @samples)
    set_policy(ctx.mixer, 1, false)
    set_policy(ctx.mixer, 2, true)
    offer(ctx, :web, 460, 5, {run, 8})
    assert [%{timestamp: start}] = tail(ctx, 500)
    assert start == 460 * 16
  end

  for kind <- [:known, :inferred] do
    @tag sink_capacity: 50, kind: kind
    test "a continuing #{kind} turn stays aligned when a listener trails by a second", ctx do
      run = if ctx.kind == :known, do: make_ref()

      recorded = drain(ctx, offers(1_000), run)

      expected = for i <- 1..1_000, into: <<>>, do: pcm(i)
      assert recorded == expected
      assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 1_000
    end
  end

  @tag sink_capacity: 50
  test "a long keyed turn stays aligned after many buffer rotations", ctx do
    run = make_ref()

    events =
      for n <- 1..320, {id, step, ack} <- [{:phone, 20, 20}, {:web, 25, 0}] do
        {@start + (n - 1) * step + ack, id, n}
      end

    expected = for i <- 1..320, into: <<>>, do: pcm(i)
    assert drain(ctx, Enum.sort(events), run) == expected
  end

  test "a hole in a source run does not retire the skipped position", ctx do
    run = make_ref()
    offer(ctx, :phone, 141, 5, {run, 12})
    offer(ctx, :phone, 161, 5, {run, 14})
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 8 * @samples)
    offer(ctx, :web, 460, 5, {run, 12})
    offer(ctx, :web, 480, 5, {run, 13})
    offer(ctx, :web, 500, 5, {run, 14})
    assert Enum.map(tail(ctx, 550), & &1.timestamp) == [121 * 16, 141 * 16, 480 * 16]
    assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 2
  end

  test "a different late payload is not a copy of the position already written", ctx do
    events =
      for n <- 1..19, {id, step, ack} <- [{:phone, 20, 20}, {:web, 39, 0}] do
        value = if n == 19 and id == :web, do: 999, else: n
        {@start + (n - 1) * step + ack, id, value}
      end

    flush_offers(ctx, Enum.sort(events))
    assert samples(ctx) == Enum.to_list(1..19) ++ [999]
    assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 18
  end

  test "a divergent payload breaks inferred alignment before a later identical frame", ctx do
    offer(ctx, :web, 121, 1)
    offer(ctx, :phone, 141, 1)
    offer(ctx, :web, 153, 22)
    offer(ctx, :phone, 161, 2)
    offer(ctx, :phone, 181, 3)
    offer(ctx, :web, 185, 3)

    assert samples(ctx) == [1, 22, 3, 3]
  end

  test "a previously unseen position before the written range is still accepted", ctx do
    run = make_ref()
    offer(ctx, :web, 121, 5, {run, 20})
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 7 * @samples)
    offer(ctx, :phone, 480, 5, {run, 19})
    assert samples(ctx) == [5, 5]
  end

  test "replacing the only listener does not replay a recently written source frame", ctx do
    run = make_ref()
    offer(ctx, :phone, 141, 8, {run, 7})
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 7 * @samples)
    assert :ok = RoomMixer.revoke_recording_egress(ctx.mixer, ctx.phone.connection_id)
    offer(ctx, :web, 460, 8, {run, 7})
    assert samples(ctx) == [8]
    assert RoomMixer.stats(ctx.mixer).recording_egress_late_duplicate_frames == 1
  end

  for type <- [:silence, :numbered] do
    @tag sound: type
    test "a listener starting four packets ahead does not displace earlier #{type} frames", ctx do
      run = make_ref()
      sound = fn n -> if ctx.sound == :silence, do: 0, else: n end

      for n <- 1..10 do
        at = @start + n * 20
        offer(ctx, :phone, at, sound.(n), {run, n - 1})
        if n <= 5, do: offer(ctx, :web, at, sound.(n + 5), {run, n + 4})
      end

      assert samples(ctx) == Enum.map(1..10, sound)
      assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 5
    end
  end

  for {join, first, late} <- [{2, 120, 0}, {6, 120, 0}, {6, 141, 20}, {6, 141, 21}] do
    @tag join: join, first: first, late: late
    test "wait sound joining at #{first} ms on packet #{join} with #{late} ms timer delay stays in order",
         ctx do
      run = make_ref()

      web = for n <- ctx.join..10, do: {ctx.first + (n - ctx.join) * 20, :web, n, nil}

      phone =
        for n <- 1..10 do
          start = @start + (n - 1) * 20 + if(n == 1, do: 0, else: ctx.late)
          {@start + n * 20 + ctx.late, :phone, n, start}
        end

      for {at, listener, n, start} <- Enum.sort(web ++ phone) do
        offer(ctx, listener, at, n, {run, n}, start)
      end

      assert samples(ctx) == Enum.to_list(1..10)
      assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 11 - ctx.join

      assert Enum.map(tail(ctx, 600), & &1.timestamp) ==
               Enum.map(phone, fn {_, _, _, start} -> start * 16 end)
    end
  end

  for kind <- [:next_cue, :legacy] do
    @tag kind: kind
    test "an output serializes a new #{kind} frame after its previous cue ends", ctx do
      offer(ctx, :web, 121, 1, {make_ref(), 0})
      offer(ctx, :web, 142, 2, {make_ref(), 0})
      offer(ctx, :web, 161, 3, if(ctx.kind == :next_cue, do: {make_ref(), 0}))
      assert samples(ctx) == [1, 2, 3]
      assert Enum.map(tail(ctx, 200), & &1.timestamp) == [121 * 16, 142 * 16, 162 * 16]
    end
  end

  for web_first <- [true, false], {first, next} <- [{0, 0}, {5, 101}] do
    @tag first: first, next: next, web_first: web_first
    test "overlapping cues #{first} and #{next} respect listener preference (web first: #{web_first})",
         ctx do
      second = make_ref()
      offer(ctx, :web, 140, ctx.next, {second, 0})
      offer(ctx, :phone, 141, ctx.first, {make_ref(), 0})
      offer(ctx, :phone, 161, ctx.next, {second, 0})

      # Different audio competes for one track. With web admitted last its
      # accepted packet at 140 ms overlaps the packet ending at 141 ms.
      {values, starts} =
        if ctx.web_first or ctx.first == ctx.next,
          do: {[ctx.first, ctx.next], [121, 141]},
          else: {[ctx.next], [140]}

      assert samples(ctx) == values
      assert Enum.map(tail(ctx, 180), &div(&1.timestamp, 16)) == starts

      assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames ==
               3 - length(values)
    end
  end

  for offset <- [0, -1, -19] do
    @tag offset: offset
    test "interrupted wait at offset #{offset} stays out of the following cue", ctx do
      wait = make_ref()
      cue = make_ref()

      for n <- 1..5 do
        offer(ctx, :web, 101 + ctx.offset + n * 20, n + 5, {wait, n + 5})
        offer(ctx, :phone, 121 + n * 20, n, {wait, n})
      end

      for n <- 0..9 do
        offer(ctx, :web, 221 + n * 20, n + 101, {cue, n})
        offer(ctx, :phone, 241 + n * 20, n + 101, {cue, n})
      end

      assert samples(ctx) == Enum.to_list(1..5) ++ Enum.to_list(101..110)
      assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 15
    end
  end

  test "a large lead never moves a wait sound past its real send window", ctx do
    run = make_ref()

    Enum.reduce(1..100, -1, fn n, last ->
      at = @start + n * 20
      offer(ctx, :phone, at, n, {run, n})
      offer(ctx, :web, at, n + 150, {run, n + 150})
      flush_due(ctx, at, last)
    end)

    offer(ctx, :web, 2_141, 251, {run, 251})
    assert List.last(samples(ctx)) == 251

    assert Enum.all?(tail(ctx, 10_000), fn frame ->
             {_sent, finish} = frame.recording_window
             frame.timestamp + @samples <= finish
           end)
  end

  @tag web_first: true
  test "a queued successor cannot mask an earlier cue overlapping a different wait", ctx do
    run = make_ref()
    offer(ctx, :web, 121, 9, {make_ref(), 9})
    offer(ctx, :web, 141, 6, {run, 5})
    offer(ctx, :phone, 151, 1, {run, 0})
    offer(ctx, :phone, 171, 2, {run, 1})
    assert samples(ctx) == [1, 2]
  end

  test "the first packet of a different cue keeps its real start on a reused output", ctx do
    a = make_ref()
    b = make_ref()
    offer(ctx, :web, 140, 6, {a, 6})
    offer(ctx, :phone, 141, 1, {a, 1})
    offer(ctx, :phone, 161, 2, {a, 2})
    offer(ctx, :web, 161, 101, {b, 1})
    offer(ctx, :phone, 181, 101, {b, 1})
    assert samples(ctx) == [1, 2, 101]
    assert Enum.map(tail(ctx, 200), & &1.timestamp) == [121 * 16, 141 * 16, 161 * 16]
  end

  for replacement <- [26..220, 101..220, 191..220, 219..220, 101..110] do
    @tag sink_capacity: 50, switch: replacement
    test "a listener two seconds behind remains aligned when the leader changes on packets #{inspect(replacement)}",
         ctx do
      frames = switch_leader(ctx, if(ctx.switch.last == 220, do: 20, else: 0))
      assert Enum.map(frames, & &1.payload) == Enum.map(1..220, &pcm/1)
      stats = RoomMixer.stats(ctx.mixer)
      assert stats.recording_egress_agent_duplicate_frames == 220
      refute nil in stats.recording_egress_selected_connection_ids
    end
  end

  @tag sink_capacity: 50, switch: 101..110
  test "a late copy of a displaced packet cannot evict current or repeat written speech", ctx do
    # The temporary listener starts 110 at 2321 ms. The returning phone
    # starts 111 at precisely that instant. Only 110 fits on the track.
    frames = switch_leader(ctx, 20)
    expected = List.delete(Enum.to_list(1..220), 111)
    assert Enum.map(frames, & &1.payload) == Enum.map(expected, &pcm/1)
    assert Enum.find(frames, &(&1.payload == pcm(110))).timestamp == 2_321 * 16
    assert Enum.find(frames, &(&1.payload == pcm(211))).timestamp == 4_321 * 16
    assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 221
  end

  defp switch_leader(ctx, delay) do
    run = make_ref()
    {:ok, replacement} = RoomMixer.open_recording_egress(ctx.mixer, "replacement")
    ctx = Map.put(ctx, :replacement, replacement)

    events =
      for i <- 1..220, listener <- [:lead, :web] do
        start = @start + (i - 1) * 20

        cond do
          listener == :web -> {start + 2_000, :web, i}
          i in ctx.switch -> {start + delay, :replacement, i}
          true -> {start + 20, :phone, i}
        end
      end

    drain_frames(ctx, Enum.sort(events), run)
  end

  for order <- [:late_first, :late_last] do
    @tag order: order
    test "a gap behind an immutable packet yields to current audio (#{order})", ctx do
      run = make_ref()
      offer(ctx, :phone, 141, 2, {run, 2})
      assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 7 * @samples)
      offer(ctx, :phone, 460, 3, {run, 3})
      if ctx.order == :late_first, do: offer(ctx, :web, 460, 1, {run, 1})
      offer(ctx, :phone, 480, 4, {run, 4})

      if ctx.order == :late_last,
        do: offer(Map.put(ctx, :late_phone, ctx.web), :late_phone, 480, 1, {run, 1}, 460)

      assert samples(ctx) == [2, 3, 4]
    end
  end

  for offset <- [451, 460, 469] do
    @tag offset: offset
    test "two delayed packets starting at #{offset} ms yield to the current packet", ctx do
      run = make_ref()
      offer(ctx, :phone, 141, 3, {run, 3})
      assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 7 * @samples)
      offer(ctx, :web, ctx.offset, 1, {run, 1})
      offer(ctx, :web, ctx.offset + 20, 2, {run, 2})
      offer(ctx, :phone, 490, 4, {run, 4})
      assert samples(ctx) == [3, 4]
      assert Enum.map(tail(ctx, 500), & &1.timestamp) == [121 * 16, 470 * 16]
      assert RoomMixer.stats(ctx.mixer).recording_egress_agent_duplicate_frames == 2
    end
  end

  @tag sink_capacity: 50
  test "a queued lower position cannot reopen an older retired range during the same flush",
       ctx do
    run = make_ref()
    events = for i <- 1..50, do: {@start + i * 20, :phone, 2 * i}
    assert byte_size(drain(ctx, events, run)) == 50 * @samples * 2
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 55 * @samples)
    assert {:ok, _} = RoomMixer.take(ctx.track, 50)
    offer(ctx, :phone, 1_141, 102, {run, 102})
    offer(ctx, :web, 1_141, 1, {run, 1})
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 57 * @samples)
    offer(Map.put(ctx, :rejected, 1), :web, 1_481, 2, {run, 2})
    assert samples(ctx) == [102, 1]
  end

  @tag sink_capacity: 50
  test "one active source keeps written positions on both sides of a gap", ctx do
    run = make_ref()
    events = for i <- 1..85, i != 2, do: {@start + i * 20, :phone, i}
    copies = [{1_861, :web, 1}, {1_881, :web, 3}]

    assert drain(ctx, events ++ copies, run) ==
             IO.iodata_to_binary(for {_, _, i} <- events, do: pcm(i))
  end

  @tag sink_capacity: 50
  test "a fragmented playback cannot grow its written history beyond the queue budget", ctx do
    run = make_ref()
    events = for i <- 1..96, do: {@start + i * 20, :phone, 2 * i}
    assert byte_size(drain(ctx, events, run)) == 96 * @samples * 2
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 103 * @samples)
    # Forgetting a fragmented range must not admit another copy.
    offer(Map.put(ctx, :rejected, 1), :web, 2_500, 2, {run, 2})
    refute 2 in samples(ctx)
    positions = :sys.get_state(ctx.mixer).recording_egress.positions
    [history] = Map.values(positions.written)
    assert length(history.spans) <= 50
  end

  @tag room_track: true
  test "only the recording caller contributes copies of a shared wait across reattachment", ctx do
    run = make_ref()
    {:ok, other} = RoomMixer.open_recording_egress(ctx.mixer, "other", "agent")
    ctx = Map.put(ctx, :other, other)
    offer(ctx, :phone, 141, 1, {run, 1})
    offer(ctx, :other, 142, 900, {run, 1})
    assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, 7 * @samples)
    :ok = RoomMixer.revoke_recording_egress(ctx.mixer, ctx.phone.connection_id)
    offer(ctx, :web, 460, 1, {run, 1})
    offer(ctx, :web, 480, 2, {run, 2})
    assert samples(ctx) == [1, 2]
    assert RoomMixer.stats(ctx.mixer).recording_egress_room_duplicate_frames == 1
  end

  test "a second output starting 24 ms later still represents the same speech turn", ctx do
    run = make_ref()

    for n <- 0..21 do
      offer(ctx, :phone, 141 + n * 20, n, {run, n})
      offer(ctx, :web, 145 + n * 20, n, {run, n})
    end

    assert samples(ctx) == Enum.to_list(0..21)
  end

  defp samples(ctx) do
    for %{payload: <<value::little-16, _::binary>>} <- tail(ctx, 10_000), do: value
  end

  defp set_policy(mixer, revision, enabled) do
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

  defp pcm(n), do: :binary.copy(<<n::little-signed-16>>, @samples)

  defp audio(ctx, cutoff), do: IO.iodata_to_binary(Enum.map(tail(ctx, cutoff), & &1.payload))

  defp play_and_flush(ctx, count, value) do
    flush_offers(ctx, for({at, id, n} <- offers(count), do: {at, id, value.(n)}))
  end

  # Poll the recording subscription during playout, as the real writer does.
  defp drain(ctx, events, run) do
    frames = drain_frames(ctx, events, run)
    IO.iodata_to_binary(Enum.map(frames, & &1.payload))
  end

  defp drain_frames(ctx, events, run) do
    {_, chunks} =
      Enum.reduce(events, {-1, []}, fn {at, listener, n}, {last, chunks} ->
        offer(ctx, listener, at, n, if(run, do: {run, n}))
        through = flush_due(ctx, at, last)
        assert {:ok, frames} = RoomMixer.take(ctx.track, 50)
        {through, [frames | chunks]}
      end)

    assert RoomMixer.stats(ctx.mixer).sink_overflows == 0
    List.flatten([Enum.reverse(chunks), tail(ctx, 22_000)])
  end

  defp flush_offers(ctx, events) do
    Enum.reduce(events, -1, fn {at, listener, n}, last ->
      offer(ctx, listener, at, n)
      flush_due(ctx, at, last)
    end)
  end

  defp flush_due(ctx, at, last) do
    due = Integer.floor_div(at - 300, 20) * @samples

    if due > last do
      assert {:ok, _} = RoomMixer.flush_through(ctx.mixer, due)
      due
    else
      last
    end
  end

  defp offers(count) do
    # Phone confirmation arrives 20 ms after the scheduled start. WebRTC
    # accepts immediately, with one extra millisecond per pacing interval.
    Enum.sort(
      for n <- 1..count, {id, ms, ack} <- [{:phone, 20, 20}, {:web, 21, 0}] do
        {@start + (n - 1) * ms + ack, id, n}
      end
    )
  end

  defp offer(ctx, listener, at, n, position \\ nil, start \\ nil) do
    :atomics.put(ctx.clock, 1, at)
    handoff = Map.fetch!(ctx, listener)

    frame =
      struct!(
        EgressAcceptedFrame,
        @identity ++
          [
            connection_id: handoff.connection_id,
            origin: if(ctx[:room_track], do: :room, else: :participant),
            source_participant_id: if(ctx[:room_track], do: "caller", else: "agent"),
            sample_rate: @rate,
            channels: 1,
            source_frame: position,
            payload: pcm(n)
          ]
      )

    start = start || at - 20

    playout =
      if listener == :phone or listener == :late_phone,
        do: {start, start, EgressHandoff.interval(handoff)}

    result = if listener == :other, do: :ignored, else: :ok
    assert ^result = EgressHandoff.offer(handoff, frame, playout)
    stats = RoomMixer.stats(ctx.mixer)
    assert stats.recording_egress_pending_frames == 0
    assert stats.recording_egress_buffer_overflows == 0
    assert stats.recording_egress_rejected_frames == Map.get(ctx, :rejected, 0)
  end

  defp tail(ctx, cutoff) do
    assert {:ok, %{"agent" => frames}} = RoomMixer.recording_tail(ctx.mixer, ctx.token, cutoff)
    frames
  end
end

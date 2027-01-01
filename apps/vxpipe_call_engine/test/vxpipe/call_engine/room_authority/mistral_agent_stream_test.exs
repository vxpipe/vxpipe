defmodule Vxpipe.CallEngine.RoomAuthority.MistralAgentStreamTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{TestHydraWire, TestSpeechWireServer, TestAudioOutputSink}
  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: Room
  alias Vxpipe.CallEngine.Event.{TextOutput, AgentSpeechStarted}
  alias Vxpipe.CallEngine.Media.PlayoutClock

  setup context do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    endpoint = TestSpeechWireServer.endpoint(server)
    ctx = Room.room(Map.get(context, :room, :hydra_mistral))

    # The fixture has a real, independently resolved agent binding. Redirect
    # only the private endpoint before the first reply.
    :sys.replace_state(ctx.capability, fn state ->
      binding = state.agent_transcription
      private = binding.private
      config = %{Keyword.fetch!(private, :config) | endpoint: endpoint}
      proof = Keyword.fetch!(private, :speech_binding)
      private = Keyword.merge(private, config: config, speech_binding: %{proof | config: config})
      %{state | agent_transcription: %{binding | private: private}}
    end)

    {:ok, ctx: ctx}
  end

  test "Voxtral 3.0 segment ends do not cut a Hydra reply or transcribe its unheard tail", %{
    ctx: ctx
  } do
    {command, clock, first, second} = speak(ctx)
    refute_receive {:speech_wire_connected, _}
    PlayoutClock.confirm(clock, 20)
    socket = accept()
    assert_audio(socket, first)
    response(socket, %{type: "turn.start"})
    delta(socket, "First")
    response(socket, %{type: "turn.end"})
    delta(socket, " words.")
    response(socket, %{type: "turn.start"})
    delta(socket, "Then")
    refute_received {:vxpipe_event, %TextOutput{}}
    PlayoutClock.confirm(clock, 40)
    assert_audio(socket, second)
    interrupt(ctx)
    assert %{"type" => "input_audio.end"} = expect(socket)
    refute_received {:vxpipe_event, %TextOutput{}}
    response(socket, %{type: "turn.end"})
    delta(socket, " more.")
    response(socket, %{type: "transcription.done", text: "First words. Then more."})
    assert_text(ctx, command, "First words. Then more.")
    assert_receive {:speech_wire_closed, ^socket}, 1_000
    refute_received {:speech_wire_connected, _}
    refute_received {:vxpipe_event, %TextOutput{}}

    end_call(ctx)
  end

  test "a premature Voxtral terminal records a gap and never publishes partial words", %{ctx: ctx} do
    {_, clock, first, _} = speak(ctx)
    PlayoutClock.confirm(clock, 20)
    socket = accept()
    assert_audio(socket, first)
    response(socket, %{type: "turn.start"})
    delta(socket, "Partial")
    response(socket, %{type: "transcription.done", text: "Partial"})
    assert_receive {:speech_wire_closed, ^socket}, 1_000
    PlayoutClock.confirm(clock, 40)
    interrupt(ctx)
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    refute_received {:speech_wire_connected, _}
    refute_received {:vxpipe_event, %TextOutput{}}

    end_call(ctx)
  end

  @tag room: :hydra_mistral_31
  test "a cut and the next reply share a wire and wait for the played boundary", %{ctx: ctx} do
    {first, clock, pcm, more} = speak(ctx, 0)
    socket = accept(:flush)
    refute_received {:speech_wire_frame, ^socket, _, _}
    PlayoutClock.confirm(clock, 20)
    assert_audio(socket, pcm)
    delta(socket, "First")
    PlayoutClock.confirm(clock, 40)
    assert_audio(socket, more)
    finish(ctx, 0)
    assert %{"type" => "input_audio.flush_now"} = expect(socket)
    refute_received {:vxpipe_event, %TextOutput{}}

    {second, next, next_pcm, _} = speak(ctx, 1)
    PlayoutClock.confirm(next, 20)
    finish(ctx, 1)
    refute_receive {:speech_wire_frame, ^socket, _, _}
    refute_received {:speech_wire_connected, _}
    delta(socket, " words.")
    response(socket, %{type: "transcription.flush_done"})
    assert_text(ctx, first, "First words.")
    assert_audio(socket, next_pcm)
    assert %{"type" => "input_audio.flush_now"} = expect(socket)
    delta(socket, "Second.")
    response(socket, %{type: "transcription.flush_done"})
    assert_text(ctx, second, "Second.")
    refute_received {:speech_wire_closed, _}
    refute_received {:speech_wire_connected, _}
    end_call(ctx)
    assert_receive {:speech_wire_closed, ^socket}, 1_000
  end

  @tag room: :hydra_mistral_31
  test "a missing flush fails just that reply and a queued reply gets a fresh connection", %{
    ctx: ctx
  } do
    {_, clock, first, second} = speak(ctx)
    socket = accept(:flush)
    PlayoutClock.confirm(clock, 40)
    assert_audio(socket, first <> second)
    delta(socket, "Unconfirmed")
    interrupt(ctx)
    assert %{"type" => "input_audio.flush_now"} = expect(socket)
    {command, next, pcm, _} = speak(ctx, 1)
    PlayoutClock.confirm(next, 20)
    finish(ctx, 1)
    refute_receive {:speech_wire_connected, _}
    [pending | _] = :sys.get_state(ctx.authority).agent_clips
    send(ctx.authority, {:vxpipe_sts_clip_expired, pending.grant.ref})
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    assert_receive {:speech_wire_closed, ^socket}, 1_000
    replacement = accept(:flush)
    assert_audio(replacement, pcm)
    assert %{"type" => "input_audio.flush_now"} = expect(replacement)
    delta(replacement, "Recovered.")
    response(replacement, %{type: "transcription.flush_done"})
    assert_text(ctx, command, "Recovered.")
    refute_received {:vxpipe_event, %TextOutput{}}
    end_call(ctx)
  end

  @tag room: :hydra_mistral_31
  test "a hold revokes a warmed connection even before playback", %{ctx: ctx} do
    speak(ctx)
    socket = accept(:flush)
    assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)
    assert_receive {:speech_wire_closed, ^socket}, 1_000
    refute_received {:speech_wire_frame, ^socket, _, _}
    refute_received {:vxpipe_event, %TextOutput{}}
    end_call(ctx)
  end

  @tag room: :hydra_mistral_31
  test "a silent flush leaves a gap and no words for the next turn", %{ctx: ctx} do
    {_, clock, first, second} = speak(ctx)
    socket = accept(:flush)
    PlayoutClock.confirm(clock, 40)
    assert_audio(socket, first <> second)
    interrupt(ctx)
    assert %{"type" => "input_audio.flush_now"} = expect(socket)
    response(socket, %{type: "transcription.flush_done"})
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    {command, next, pcm, _} = speak(ctx, 1)
    PlayoutClock.confirm(next, 20)
    finish(ctx, 1)
    assert_audio(socket, pcm)
    assert %{"type" => "input_audio.flush_now"} = expect(socket)
    delta(socket, "Second.")
    response(socket, %{type: "transcription.flush_done"})
    assert_text(ctx, command, "Second.")
    refute_received {:speech_wire_connected, _}
    end_call(ctx)
  end

  @tag room: :hydra_mistral_31
  test "a listener leaving before playback retires the idle recognizer", %{ctx: ctx} do
    speak(ctx)
    socket = accept(:flush)
    authority = :sys.get_state(ctx.authority).media_policy_authority

    assert {:ok, _} =
             CallEngine.MediaPolicy.Authority.leave(authority, ctx.command.participant_id)

    assert_receive {:speech_wire_closed, ^socket}, 1_000
    refute_received {:speech_wire_frame, ^socket, _, _}
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  @tag room: :hydra_mistral_31
  test "a terminal response instead of a flush never publishes provisional words", %{ctx: ctx} do
    {_, clock, first, second} = speak(ctx)
    socket = accept(:flush)
    PlayoutClock.confirm(clock, 40)
    assert_audio(socket, first <> second)
    delta(socket, "Stale")
    interrupt(ctx)
    assert %{"type" => "input_audio.flush_now"} = expect(socket)
    response(socket, %{type: "transcription.done", text: "Stale"})
    assert_receive {:speech_wire_closed, ^socket}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    refute_received {:vxpipe_event, %TextOutput{}}
    end_call(ctx)
  end

  for blocked <- [:stream, :socket] do
    @tag room: :hydra_mistral_31
    test "a hold discards audio waiting inside the #{blocked}", %{ctx: ctx} do
      {_, clock, first, _} = speak(ctx)
      socket = accept(:flush)
      PlayoutClock.confirm(clock, 20)
      assert_audio(socket, first)
      owner = stream_owner(ctx)
      %{lease: {job, _}, wire: wire} = :sys.get_state(owner)
      {sender, target} = if unquote(blocked) == :stream, do: {job, owner}, else: {owner, wire}
      :ok = :sys.suspend(target)

      try do
        1 = :erlang.trace(sender, true, [:send])
        PlayoutClock.confirm(clock, 40)
        assert_receive {:trace, ^sender, :send, {:"$gen_call", _, _}, ^target}, 1_000
        :erlang.trace(sender, false, [:send])
        monitor = Process.monitor(job)
        assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)
        assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
      after
        :ok = :sys.resume(target)
      end

      assert_receive {:speech_wire_closed, ^socket}, 1_000
      refute_received {:speech_wire_frame, ^socket, _, _}
      refute_received {:vxpipe_event, %TextOutput{}}
      end_call(ctx)
    end
  end

  @tag room: :hydra_mistral_31
  test "an idle close replaces only the socket on the next authorized reply", %{ctx: ctx} do
    {command, clock, first, second} = speak(ctx)
    socket = accept(:flush)
    PlayoutClock.confirm(clock, 40)
    assert_audio(socket, first <> second)
    interrupt(ctx)
    assert %{"type" => "input_audio.flush_now"} = expect(socket)
    delta(socket, "First.")
    response(socket, %{type: "transcription.flush_done"})
    assert_text(ctx, command, "First.")
    wire = :sys.get_state(stream_owner(ctx)).wire
    monitor = Process.monitor(wire)
    send(socket, :close)
    assert_receive {:DOWN, ^monitor, :process, ^wire, _}, 1_000
    refute_receive {:speech_wire_connected, _}
    {next_command, next, pcm, _} = speak(ctx, 1)
    replacement = accept(:flush)
    PlayoutClock.confirm(next, 20)
    finish(ctx, 1)
    assert_audio(replacement, pcm)
    assert %{"type" => "input_audio.flush_now"} = expect(replacement)
    delta(replacement, "Second.")
    response(replacement, %{type: "transcription.flush_done"})
    assert_text(ctx, next_command, "Second.")
    refute_received {:test_archive_fact, %{kind: :agent_transcript_unavailable}}
    refute_received {:speech_wire_connected, _}
    end_call(ctx)
  end

  defp stream_owner(ctx) do
    private = :sys.get_state(ctx.capability).agent_transcription.private
    GenServer.whereis(Keyword.fetch!(private, :agent_stream))
  end

  defp speak(ctx, n \\ 0) do
    id = "turn-#{n}"
    wire = ctx.provider
    {:ok, config} = CallEngine.Provider.MorseCode.Config.new()
    {:ok, caller_pcm} = CallEngine.Provider.MorseCode.Encoder.encode(config, "HI")
    Room.push_frame(ctx, n, if(n == 0, do: caller_pcm))
    assert_receive {:hydra_sent, ^wire, %{"type" => "input_audio_buffer.append"}}, 1_000
    TestHydraWire.deliver(wire, %{type: "input_audio_buffer.speech_started", item_id: id})
    TestHydraWire.deliver(wire, %{type: "input_audio_buffer.speech_stopped", item_id: id})
    TestHydraWire.deliver(wire, %{type: "response.created", response: %{id: id}})
    first = :binary.copy(<<n + 1, 0>>, 320)
    second = :binary.copy(<<2, 0>>, 320)
    generated = if n == 0, do: first <> second <> :binary.copy(<<77, 0>>, 320), else: first

    TestHydraWire.deliver(wire, %{
      type: "response.output_audio.delta",
      response_id: id,
      delta: Base.encode64(generated)
    })

    assert_receive {:test_audio_output, _, %{playout_clock: clock}}, 1_500
    assert_receive {:vxpipe_event, %AgentSpeechStarted{command_id: command}}, 1_000
    {command, clock, first, second}
  end

  defp interrupt(ctx), do: finish(ctx, 0)

  defp finish(ctx, n) do
    id = "turn-#{n}"
    wire = ctx.provider
    TestHydraWire.deliver(wire, %{type: "response.output_audio.done", response_id: id})

    TestHydraWire.deliver(wire, %{type: "response.done", response: %{id: id, status: "completed"}})

    assert_receive {:test_audio_output_finish, _, _}, 1_000

    if n == 0 do
      :ok = TestAudioOutputSink.playback_progress(ctx.sink, 40, 60)
      TestHydraWire.deliver(wire, %{type: "response.barge_in", reason: "interrupted"})
    else
      :ok = TestAudioOutputSink.playback_progress(ctx.sink, 20, 20)
      :ok = TestAudioOutputSink.playback_completed(ctx.sink)
    end
  end

  defp end_call(ctx) do
    assert :ok =
             CallEngine.end_call(ctx.plan.tenant_id, ctx.plan.room_id, ctx.opened.incarnation_id)
  end

  defp accept(mode \\ :terminal) do
    model =
      if mode == :flush,
        do: "voxtral-mini-transcribe-realtime-3-1",
        else: "voxtral-mini-transcribe-realtime-3-0"

    assert_receive {:speech_wire_connected, socket}, 1_500

    response(socket, %{
      type: "session.created",
      session: %{model: model}
    })

    assert %{"type" => "session.update", "session" => settings} = expect(socket)

    if mode == :flush do
      refute Map.has_key?(settings, "turn_detection")
    else
      assert settings["turn_detection"] == %{}
    end

    response(socket, %{type: "session.updated", session: settings})
    socket
  end

  defp assert_audio(socket, pcm) do
    assert %{"type" => "input_audio.append", "audio" => encoded} = expect(socket)
    assert Base.decode64!(encoded) == pcm
  end

  defp assert_text(ctx, command, phrase) do
    assert_receive {:vxpipe_event,
                    %TextOutput{text: ^phrase, command_id: ^command, participant_id: agent}},
                   2_000

    assert agent == ctx.agent.participant_id
  end

  defp expect(socket) do
    assert_receive {:speech_wire_frame, ^socket, :text, message}, 2_000
    JSON.decode!(message)
  end

  defp delta(socket, text), do: response(socket, %{type: "transcription.text.delta", text: text})
  defp response(socket, message), do: send(socket, {:send, [text: JSON.encode!(message)]})
end

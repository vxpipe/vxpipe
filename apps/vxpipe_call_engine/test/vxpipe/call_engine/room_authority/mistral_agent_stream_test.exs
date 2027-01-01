defmodule Vxpipe.CallEngine.RoomAuthority.MistralAgentStreamTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{TestHydraWire, TestSpeechWireServer, TestAudioOutputSink}
  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: Room
  alias Vxpipe.CallEngine.Event.{TextOutput, AgentSpeechStarted}
  alias Vxpipe.CallEngine.Media.PlayoutClock

  setup do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    endpoint = TestSpeechWireServer.endpoint(server)
    ctx = Room.room(:hydra_mistral)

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

    assert :ok =
             CallEngine.end_call(ctx.plan.tenant_id, ctx.plan.room_id, ctx.opened.incarnation_id)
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

    assert :ok =
             CallEngine.end_call(ctx.plan.tenant_id, ctx.plan.room_id, ctx.opened.incarnation_id)
  end

  defp speak(ctx) do
    id = "reply"
    wire = ctx.provider
    {:ok, config} = CallEngine.Provider.MorseCode.Config.new()
    {:ok, caller_pcm} = CallEngine.Provider.MorseCode.Encoder.encode(config, "HI")
    Room.push_frame(ctx, 0, caller_pcm)
    assert_receive {:hydra_sent, ^wire, %{"type" => "input_audio_buffer.append"}}, 1_000
    TestHydraWire.deliver(wire, %{type: "input_audio_buffer.speech_started", item_id: id})
    TestHydraWire.deliver(wire, %{type: "input_audio_buffer.speech_stopped", item_id: id})
    TestHydraWire.deliver(wire, %{type: "response.created", response: %{id: id}})
    first = :binary.copy(<<1, 0>>, 320)
    second = :binary.copy(<<2, 0>>, 320)
    generated = first <> second <> :binary.copy(<<77, 0>>, 320)

    TestHydraWire.deliver(wire, %{
      type: "response.output_audio.delta",
      response_id: id,
      delta: Base.encode64(generated)
    })

    assert_receive {:test_audio_output, _, %{playout_clock: clock}}, 1_500
    assert_receive {:vxpipe_event, %AgentSpeechStarted{command_id: command}}, 1_000
    {command, clock, first, second}
  end

  defp interrupt(ctx) do
    id = "reply"
    wire = ctx.provider
    TestHydraWire.deliver(wire, %{type: "response.output_audio.done", response_id: id})

    TestHydraWire.deliver(wire, %{type: "response.done", response: %{id: id, status: "completed"}})

    assert_receive {:test_audio_output_finish, _, _}, 1_000

    :ok = TestAudioOutputSink.playback_progress(ctx.sink, 40, 60)
    TestHydraWire.deliver(wire, %{type: "response.barge_in", reason: "interrupted"})
  end

  defp accept do
    assert_receive {:speech_wire_connected, socket}, 1_500

    response(socket, %{
      type: "session.created",
      session: %{model: "voxtral-mini-transcribe-realtime-3-0"}
    })

    assert %{"type" => "session.update", "session" => settings} = expect(socket)
    assert settings["turn_detection"] == %{}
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

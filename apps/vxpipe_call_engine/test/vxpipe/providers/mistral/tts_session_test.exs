defmodule Vxpipe.Providers.Mistral.TTSSessionTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session}
  alias Vxpipe.CallEngine.TestSpeechWireServer, as: Wire
  alias Vxpipe.Providers.Mistral.{TTS, TTSSession}

  test "two flushed utterances deliver credited samples before completion over one socket" do
    {session, wire} = start_session()

    for text <- ["Opening greeting", "Tool reply"] do
      handle = speak(session, wire, text)
      pcm = <<1, 0, 2, 0>>
      <<prefix::binary-size(17), rest::binary>> = wave(pcm)
      delta(wire, prefix)
      delta(wire, rest)
      assert_receive {:vxpipe_speech_audio, %Audio{payload: ^pcm, request_ref: ref} = audio}, 1000
      assert ref == handle.ref
      assert :ok = Session.ack_audio(session, audio)
      refute_received {:vxpipe_speech, %Event{kind: :completed}}
      deliver(wire, %{type: "speech.audio.done"})
      assert %Event{kind: :completed, request_ref: ^ref} = next(session)
      assert :ok = Session.settle_output(session, handle, 1)
    end
  end

  @tag :untimed_interruption
  test "untimed playback keeps measured bytes while draining the interrupted request" do
    {session, wire} = start_session(usage: true)
    text = "One two."
    %{ref: request} = speak(session, wire, text)
    pcm = :binary.copy(<<1, 0>>, 4_800)
    delta(wire, wave(pcm))

    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^request, payload: ^pcm} = audio},
                   1_000

    assert :ok = Session.validate_audio(session, audio)
    assert :ok = Session.ack_audio(session, audio)
    assert {:ok, ticket} = Session.fence_output(session, request)
    assert {:error, :invalid_playback} = Session.cancel(session, ticket, 201)
    assert {:ok, playback} = Session.cancel(session, ticket, 100)
    assert playback.request_played_ms == 100
    deliver(wire, %{type: "speech.audio.done"})
    assert %Event{kind: :cancelled, request_ref: ^request, usage: usage} = next(session)
    assert usage.usage_identity.provider == :mistral
    assert usage.usage_identity.model == "voxtral-mini-tts-3-0"
    assert usage.input_characters == 8 and usage.generated_bytes == 9_600
    refute_received {:vxpipe_tts_timing, ^session, ^request, _}

    assert :no_cut =
             Vxpipe.CallEngine.Speech.PlaybackText.cut(nil, text, playback.request_played_ms)

    assert {:ok, ^playback} = Session.cancel(session, ticket, 100)
    refute_received {:vxpipe_speech, %Event{session: ^session, request_ref: ^request}}
    assert :ok = Session.close(session)
  end

  test "a host tool interrupts the opening generation before a new reply is admitted" do
    {session, wire} = start_session()
    handle = speak(session, wire, "Opening")
    alias Vxpipe.CallEngine.Tool.{Context, InvocationBinding, InvocationExecution}

    binding = %InvocationBinding{
      name: "stop_opening",
      handler: {:host, __MODULE__},
      conversation_mode: :blocking
    }

    context = %Context{
      tenant_id: "test-tenant",
      room_id: "test-room",
      incarnation_id: "incarnation",
      source_participant_id: "caller",
      agent_participant_id: "assistant",
      connection_id: "web",
      command_id: "opening",
      correlation_id: "tool-turn",
      source_capability: self()
    }

    tool = Task.async(fn -> InvocationExecution.run(binding, %{}, context, 1024) end)
    assert_receive {:interrupt_opening, worker}
    {:ok, ticket} = Session.fence_output(session, handle.ref)
    {:ok, _} = Session.cancel(session, ticket, 0)
    delta(wire, wave(<<9, 0>>))
    deliver(wire, %{type: "speech.audio.done"})
    assert %Event{kind: :cancelled} = next(session)
    send(worker, :opening_interrupted)
    assert {:ok, %{"interrupted" => true}} = Task.await(tool)
    speak(session, wire, "Tool reply")
    delta(wire, wave(<<3, 0>>))
    refute_received {:speech_wire_connected, _}
    assert_receive {:vxpipe_speech_audio, %Audio{payload: <<3, 0>>}}, 1000
    refute_received {:vxpipe_speech_audio, %Audio{payload: <<9, 0>>}}
  end

  test "an interruption releases outstanding credit and discards the tail before reusing the socket" do
    {session, wire} = start_session()
    %{ref: request} = speak(session, wire, "First")
    <<prefix::binary-size(46), tail::binary>> = wave(<<1, 0, 9, 0>>)
    delta(wire, prefix)
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^request, payload: <<1, 0>>}}, 1000
    assert {:ok, ticket} = Session.fence_output(session, request)
    assert {:ok, _} = Session.cancel(session, ticket, 0)
    delta(wire, tail)
    deliver(wire, %{type: "speech.audio.done"})
    assert %Event{kind: :cancelled, request_ref: ^request} = next(session)
    %{ref: next_ref} = speak(session, wire, "Second")
    delta(wire, wave(<<2, 0>>))

    assert_receive {:vxpipe_speech_audio,
                    %Audio{request_ref: ^next_ref, payload: <<2, 0>>} = audio},
                   1000

    assert :ok = Session.ack_audio(session, audio)
    deliver(wire, %{type: "speech.audio.done"})
    assert %Event{kind: :completed, request_ref: ^next_ref} = next(session)
    refute_received {:vxpipe_speech_audio, _}
    refute_received {:speech_wire_connected, _}
  end

  test "missing done fails closed without a second handshake" do
    {session, wire} = start_session()
    %{ref: request} = speak(session, wire, "Interrupted")
    assert {:ok, ticket} = Session.fence_output(session, request)
    assert {:ok, _} = Session.cancel(session, ticket, 0)
    send(Session.provider(session), {:cancel_timeout, request})
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
    refute_received {:speech_wire_connected, _}
    refute_received {:vxpipe_speech, %Event{kind: :cancelled}}
  end

  for invalid <- [:width, :base64, :error, :timeout] do
    test "fails closed on #{invalid} during an active generation" do
      {session, wire} = start_session()
      handle = speak(session, wire, "Hi")

      case unquote(invalid) do
        :width -> delta(wire, wave(<<1, 2>>, 8))
        :base64 -> deliver(wire, %{type: "speech.audio.delta", audio_data: "invalid!"})
        :error -> deliver(wire, %{type: "error", error: %{code: 403}})
        :timeout -> send(Session.provider(session), {:request_timeout, handle.ref})
      end

      assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
      refute_received {:vxpipe_speech_audio, _}
    end
  end

  # A host tool requests interruption from the capability owner, which holds playback authority.
  def execute(%{}, %{source_capability: owner}) do
    send(owner, {:interrupt_opening, self()})

    receive do
      :opening_interrupted -> {:ok, %{"interrupted" => true}}
    after
      2000 -> {:error, :timeout}
    end
  end

  defp wave(pcm, bits \\ 16),
    do:
      <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
        1::little-16, 24_000::little-32, 48_000::little-32, 2::little-16, bits::little-16, "data",
        byte_size(pcm)::little-32, pcm::binary>>

  defp start_session(overrides \\ []) do
    server = start_supervised!({Wire, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = TTS.new(api_key: "synthetic-key", voice: "voice_447")

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: TTSSession,
        usage: Keyword.get(overrides, :usage, false),
        options: [voice: "voice_447"],
        private: [config: %{config | endpoint: Wire.endpoint(server)}]
      )

    assert_receive {:speech_wire_connected, wire}, 1000
    handshake(wire)
    assert %Event{kind: :ready, readiness: :provider_acknowledged} = next(session)
    {session, wire}
  end

  defp handshake(wire) do
    deliver(wire, %{type: "session.created", session: %{}})
    assert_receive {:speech_wire_frame, ^wire, :text, update}, 1000
    assert %{"type" => "session.update", "session" => settings} = JSON.decode!(update)

    assert settings == %{
             "voice" => "voice_447",
             "streaming_mode" => "responsive",
             "response_format" => "wav"
           }

    deliver(wire, %{type: "session.updated", session: settings})
  end

  defp speak(session, wire, text) do
    assert {:ok, handle} = Session.speak(session, text)
    assert_receive {:speech_wire_frame, ^wire, :text, append}
    assert JSON.decode!(append) == %{"type" => "input_text.append", "text" => text}
    assert_receive {:speech_wire_frame, ^wire, :text, flush}
    assert JSON.decode!(flush) == %{"type" => "input_text.flush"}
    assert %Event{kind: :input_submitted} = next(session)
    handle
  end

  defp delta(wire, bytes),
    do: deliver(wire, %{type: "speech.audio.delta", audio_data: Base.encode64(bytes)})

  defp deliver(wire, event), do: send(wire, {:send, [text: JSON.encode!(event)]})

  defp next(session) do
    assert_receive {:vxpipe_speech, %Event{session: ^session} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end
end

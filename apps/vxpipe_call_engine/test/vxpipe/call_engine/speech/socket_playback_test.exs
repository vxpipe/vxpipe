defmodule Vxpipe.CallEngine.Speech.SocketPlaybackTest do
  use ExUnit.Case, async: true
  @moduletag :integration
  @moduletag :socket_playback
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, ContextTTSSocket, Event, Session}
  alias Vxpipe.CallEngine.TestSpeechWireServer, as: Server
  alias Vxpipe.Providers.{AssemblyAI, Cartesia, Deepgram, ElevenLabs, Inworld, Rime, Soniox}

  @cartesia_voice "db6b0ed5-d5d3-463d-ae85-518a07d3c2b4"
  @eleven_voice "JBFqnCBsd6RMkjVDRZzb"

  # Exercise only local WebSocket peers. Each response starts with playable
  # PCM. Hold the tail and terminal until the test has validated that PCM.
  for {provider, driver, options} <- [
        {AssemblyAI.TTSSession, AssemblyAI.TTS, [model: "assemblyai-tts-1", voice: "aai-kyla"]},
        {Cartesia.TTSSession, Cartesia.TTS, [model: "sonic-3.6", voice: @cartesia_voice]},
        {Cartesia.TTSSession, Cartesia.TTS,
         [model: "sonic-3.6-2026-08-27", voice: @cartesia_voice]},
        {Cartesia.TTSSession, Cartesia.TTS, [model: "sonic-3.5", voice: @cartesia_voice]},
        {Cartesia.TTSSession, Cartesia.TTS, [model: "sonic-3", voice: @cartesia_voice]},
        {Deepgram.TTSSession, Deepgram.FluxTextToSpeech,
         [model: "flux-haley-en", encoding: :linear16]},
        {ElevenLabs.TTSSession, ElevenLabs.TTS,
         [model: "eleven_flash_v2_5", voice: @eleven_voice]},
        {ElevenLabs.TTSSession, ElevenLabs.TTS,
         [model: "eleven_multilingual_v2", voice: @eleven_voice]},
        {Inworld.TTSSession, Inworld.TTS, [model: "inworld-tts-2", voice: "Ashley"]},
        {Rime.TTSSession, Rime.TTS, [model: "coda", speaker: "astra"]},
        {Soniox.TTSSession, Soniox.TTS, [model: "tts-rt-v2"]}
      ] do
    @tag provider: provider, driver: driver, options: options
    test "#{Keyword.fetch!(options, :model)} stops on a rate-limited upgrade", ctx do
      session = start_session(ctx, :rate_limit)
      assert_receive :speech_wire_rate_limited, 1_000
      assert_receive {:vxpipe_speech_closed, ^session, _reason}, 2_000
      assert_closed(session)
    end

    @tag provider: provider, driver: driver, options: options
    test "#{Keyword.fetch!(options, :model)} reports a peer that expires between requests", ctx do
      %{session: session, socket: socket} = peer = connect(ctx)
      play(peer, 0, "One", :completed)
      refute_receive {:vxpipe_speech_closed, ^session, _}, 100
      send(socket, {:close_with_status, 1001})
      assert_receive {:speech_wire_closed, ^socket}, 1_000
      assert_receive {:vxpipe_speech_closed, ^session, _reason}, 2_000
      assert_closed(session)
    end

    @tag provider: provider, driver: driver, options: options
    test "#{Keyword.fetch!(options, :model)} plays again on one socket after a credited interruption",
         ctx do
      peer = connect(ctx)
      play(peer, 0, "One", :completed)
      # Five packet intervals with no outstanding request. Real provider
      # idle expiry is outside this local transport check.
      refute_receive {:speech_wire_closed, _}, 100
      play(peer, 1, "Two", :cancelled)
      play(peer, 2, "Three", :completed)
      assert :ok = Session.close(peer.session)
      socket = peer.socket
      assert_receive {:speech_wire_closed, ^socket}, 1_000
      refute_received {:speech_wire_authorization, _}
      refute_received {:speech_wire_connected, _}
      refute_received {:vxpipe_speech_audio, _}
    end
  end

  defp assert_closed(session) do
    assert {:error, :closed} = Session.speak(session, "Next")
    refute_receive {:speech_wire_authorization, _}, 100
    refute_received {:speech_wire_connected, _}
    refute_received {:vxpipe_speech, %Event{session: ^session}}
    refute_received {:vxpipe_speech_audio, _}
  end

  defp start_session(ctx, response) do
    server = start_supervised!({Server, owner: self(), response: response})
    tree = start_supervised!({CapabilityTree, owner: self()})
    url = Server.endpoint(server)
    assert "ws://127.0.0.1:" <> _ = url
    private = private(ctx.driver, ctx.options, url)

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: ctx.provider,
               options: ctx.options,
               private: private,
               usage: true
             )

    assert_receive {:speech_wire_authorization, _}, 1_000
    session
  end

  defp connect(ctx) do
    session = start_session(ctx, :upgrade)
    assert_receive {:speech_wire_connected, socket}, 1_000
    peer = %{session: session, socket: socket, driver: ctx.driver}
    ready(peer)
    event(session, :ready)
    peer
  end

  defp private(Inworld.TTS, options, url) do
    assert {:ok, config} = Inworld.TTS.new([api_key: "Zml4dHVyZQ=="] ++ options)
    [config: config, wire_module: __MODULE__, wire_options: [endpoint: url]]
  end

  defp private(driver, options, url) do
    credentials =
      if driver == Soniox.TTS, do: [region: "eu", api_key: "fixture"], else: [api_key: "fixture"]

    assert {:ok, config} = driver.new(credentials ++ options)
    config = %{config | endpoint: url}
    assert "ws://127.0.0.1:" <> _ = driver.connection_options(config).url
    [config: config]
  end

  # Substitute only the endpoint for the one driver with a pinned host.
  def accepts?(provider), do: provider == Inworld.TTSSession
  defdelegate close(socket, goodbye), to: ContextTTSSocket
  defdelegate send_control(socket, message), to: ContextTTSSocket

  def start_link(options) do
    url = options |> Keyword.fetch!(:transport_options) |> Keyword.fetch!(:endpoint)

    options
    |> Keyword.update!(:connection, &%{&1 | url: url})
    |> Keyword.put(:transport_options, [])
    |> ContextTTSSocket.start_link()
  end

  defp ready(%{driver: AssemblyAI.TTS} = peer),
    do:
      deliver(peer, %{
        type: "Begin",
        configuration: %{
          model: "assemblyai-tts-1",
          encoding: "pcm_s16le",
          sample_rate: 16_000,
          word_boundaries: false
        }
      })

  defp ready(%{driver: Deepgram.FluxTextToSpeech} = peer),
    do: deliver(peer, %{type: "Connected", request_id: "wire"})

  defp ready(_), do: :ok

  defp play(%{session: session} = peer, index, text, outcome) do
    assert {:ok, %{ref: ref} = handle} = Session.speak(session, text)
    context = open(peer, text, index)
    assert %Event{request_ref: ^ref} = event(session, :input_submitted)
    pcm = :binary.copy(<<index + 1, 0>>, 320)
    audio(peer, context, pcm)
    packet = receive_audio(session, ref, pcm)
    refute_received {:vxpipe_speech, %Event{request_ref: ^ref, kind: :completed}}
    finish(peer, context, packet, outcome)
    assert %Event{request_ref: ^ref, usage: usage} = event(session, outcome)
    assert usage.input_characters == String.length(text)
    assert usage.session == session
    assert usage.request_ref == ref
    assert usage.generation == outcome
    assert usage.generated_bytes == 1_280

    if outcome == :completed do
      assert :ok = Session.settle_output(session, handle, 40)
    end

    refute_received {:speech_wire_connected, _}
    refute_received {:vxpipe_speech_audio, _}
  end

  defp finish(peer, context, packet, :completed) do
    assert :ok = Session.ack_audio(peer.session, packet)
    tail = :binary.copy(<<9, 0>>, 320)
    audio(peer, context, tail)
    final = receive_audio(peer.session, packet.request_ref, tail)
    assert :ok = Session.ack_audio(peer.session, final)
    terminal(peer, context, :completed)
  end

  defp finish(peer, context, packet, :cancelled) do
    # Confirm one frame, hold credit for the next, then cancel. The tail
    # must never reach either this or the following request.
    assert :ok = Session.ack_audio(peer.session, packet)
    held = :binary.copy(<<7, 0>>, 320)
    audio(peer, context, held)
    receive_audio(peer.session, packet.request_ref, held)
    assert {:ok, ticket} = Session.fence_output(peer.session, packet.request_ref)
    assert {:ok, playback} = Session.cancel(peer.session, ticket, 20)
    assert playback.request_played_ms == 20
    assert playback.session_played_ms == 60
    cancel(peer, context)
    audio(peer, context, :binary.copy(<<8, 0>>, 320))
    terminal(peer, context, :cancelled)
  end

  defp receive_audio(session, ref, pcm) do
    assert_receive {:vxpipe_speech_audio, %Audio{} = packet}, 1_000
    assert %Audio{session: ^session, request_ref: ^ref, payload: ^pcm} = packet
    assert :ok = Session.validate_audio(session, packet)
    packet
  end

  defp open(%{driver: AssemblyAI.TTS} = peer, text, index) do
    assert %{"type" => "Generate", "text" => ^text} = frame(peer)
    assert %{"type" => "Flush"} = frame(peer)
    index
  end

  defp open(%{driver: Cartesia.TTS} = peer, text, _) do
    assert %{"transcript" => ^text, "context_id" => id} = frame(peer)
    id
  end

  defp open(%{driver: ElevenLabs.TTS} = peer, text, _) do
    assert %{"text" => " ", "context_id" => id} = frame(peer)
    assert %{"text" => ^text, "context_id" => ^id} = frame(peer)
    assert %{"flush" => true, "context_id" => ^id} = frame(peer)
    assert %{"close_context" => true, "context_id" => ^id} = frame(peer)
    id
  end

  defp open(%{driver: Deepgram.FluxTextToSpeech} = peer, text, index) do
    assert %{"type" => "Speak", "text" => ^text} = frame(peer)
    assert %{"type" => "Flush"} = frame(peer)
    id = "speech-#{index}"
    deliver(peer, %{type: "SpeechStarted", request_id: "wire", speech_id: id})
    id
  end

  defp open(%{driver: Inworld.TTS} = peer, text, _) do
    assert %{"contextId" => id, "create" => %{}} = frame(peer)
    assert %{"contextId" => ^id, "sendText" => %{"text" => ^text}} = frame(peer)
    assert %{"contextId" => ^id, "closeContext" => %{}} = frame(peer)
    id
  end

  defp open(%{driver: Rime.TTS} = peer, text, _) do
    assert %{"text" => ^text, "contextId" => id} = frame(peer)
    assert %{"operation" => "flush"} = frame(peer)
    id
  end

  defp open(%{driver: Soniox.TTS} = peer, text, _) do
    assert %{"stream_id" => id} = frame(peer)
    assert %{"stream_id" => ^id, "text" => ^text, "text_end" => true} = frame(peer)
    id
  end

  defp audio(%{driver: Deepgram.FluxTextToSpeech} = peer, _, pcm),
    do: send(peer.socket, {:send, [binary: pcm]})

  defp audio(peer, id, pcm) do
    encoded = Base.encode64(pcm)

    payload =
      case peer.driver do
        AssemblyAI.TTS -> %{type: "Audio", flush_id: id, audio: encoded}
        Cartesia.TTS -> %{type: "chunk", context_id: id, data: encoded, done: false}
        ElevenLabs.TTS -> %{contextId: id, audio: encoded}
        Inworld.TTS -> %{result: %{contextId: id, audioChunk: %{audioContent: encoded}}}
        Rime.TTS -> %{type: "chunk", data: encoded}
        Soniox.TTS -> %{stream_id: id, audio: encoded}
      end

    deliver(peer, payload)
  end

  defp cancel(%{driver: AssemblyAI.TTS} = peer, _),
    do: assert(%{"type" => "Cancel"} = frame(peer))

  defp cancel(%{driver: Cartesia.TTS} = peer, id),
    do: assert(%{"cancel" => true, "context_id" => ^id} = frame(peer))

  defp cancel(%{driver: Inworld.TTS} = peer, id),
    do: assert(%{"cancelContext" => %{}, "contextId" => ^id} = frame(peer))

  defp cancel(%{driver: Soniox.TTS} = peer, id),
    do: assert(%{"cancel" => true, "stream_id" => ^id} = frame(peer))

  defp cancel(%{driver: Deepgram.FluxTextToSpeech} = peer, _),
    do: assert(%{"type" => "Interrupt", "playback_offset" => %{"value" => 60}} = frame(peer))

  defp cancel(%{driver: driver}, _) when driver in [ElevenLabs.TTS, Rime.TTS], do: :drain

  defp terminal(%{driver: AssemblyAI.TTS} = peer, id, :completed),
    do: deliver(peer, %{type: "FlushDone", flush_id: id})

  defp terminal(%{driver: AssemblyAI.TTS} = peer, _, :cancelled),
    do: deliver(peer, %{type: "Cancelled"})

  defp terminal(%{driver: Cartesia.TTS} = peer, id, _),
    do: deliver(peer, %{type: "done", context_id: id, done: true})

  defp terminal(%{driver: ElevenLabs.TTS} = peer, id, _),
    do: deliver(peer, %{isFinal: true, contextId: id})

  defp terminal(%{driver: Inworld.TTS} = peer, id, _),
    do: deliver(peer, %{result: %{contextId: id, contextClosed: %{}}})

  defp terminal(%{driver: Rime.TTS} = peer, _, _), do: deliver(peer, %{type: "done"})

  defp terminal(%{driver: Soniox.TTS} = peer, id, outcome) do
    if outcome == :completed, do: deliver(peer, %{stream_id: id, audio: "", audio_end: true})
    deliver(peer, %{stream_id: id, terminated: true})
  end

  defp terminal(%{driver: Deepgram.FluxTextToSpeech} = peer, id, :completed),
    do: deliver(peer, %{type: "SpeechMetadata", request_id: "wire", speech_id: id})

  defp terminal(%{driver: Deepgram.FluxTextToSpeech} = peer, id, :cancelled),
    do:
      deliver(peer, %{
        type: "SpeechInterrupted",
        request_id: "wire",
        metadata: %{speech_id: id},
        audio_played_ms: 60,
        text_spoken: "Two",
        text_remaining: ""
      })

  defp deliver(peer, payload), do: send(peer.socket, {:send, [text: JSON.encode!(payload)]})

  defp frame(%{socket: socket}) do
    assert_receive {:speech_wire_frame, ^socket, :text, payload}, 1_000
    JSON.decode!(payload)
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session} = event}, 1_000
    assert event.kind == kind
    assert :ok = Session.ack(session, event)
    event
  end
end

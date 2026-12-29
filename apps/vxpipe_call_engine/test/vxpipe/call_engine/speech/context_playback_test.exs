defmodule Vxpipe.CallEngine.Speech.ContextPlaybackTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Speech.{
    Audio,
    CapabilityTree,
    ContextTTSSocket,
    Event,
    PlaybackText,
    Session
  }

  alias Vxpipe.CallEngine.TestSpeechWireServer, as: Server
  alias Vxpipe.Providers.{AssemblyAI, Inworld, Soniox}

  @moduletag :timed_interruption
  @text "One two"
  @pcm :binary.copy(<<1, 0>>, 3_200)

  test "Soniox character times give credit only for the first word on cancellation" do
    {session, peer, request} = start(Soniox.TTSSession, [])
    assert %{"stream_id" => id, "return_timestamps" => true, "model" => "tts-rt-v2"} = frame(peer)
    assert %{"stream_id" => ^id, "text" => @text} = frame(peer)

    deliver(peer, %{
      stream_id: id,
      audio: Base.encode64(@pcm),
      timestamps: %{
        characters: String.graphemes(@text),
        character_start_times_seconds: [0, 0.02, 0.04, 0.06, 0.12, 0.14, 0.16],
        character_end_times_seconds: [0.02, 0.04, 0.06, 0.08, 0.14, 0.16, 0.18]
      }
    })

    evidence = timing(session, request, :character)
    credit(session, request)
    interrupt(session, request, evidence)
    assert %{"cancel" => true, "stream_id" => ^id} = frame(peer)
    deliver(peer, %{stream_id: id, terminated: true})
    check_usage(event(session, :cancelled), request, :soniox, "tts-rt-v2")
    assert :ok = Session.close(session)
  end

  test "Inworld word times arriving after PCM still precede the interruption" do
    {session, peer, request} = start(Inworld.TTSSession, voice: "Ashley")
    assert %{"contextId" => id, "create" => %{"timestampType" => "WORD"}} = frame(peer)
    assert %{"contextId" => ^id, "sendText" => %{"text" => @text}} = frame(peer)
    assert %{"contextId" => ^id, "closeContext" => %{}} = frame(peer)
    deliver(peer, %{result: %{contextId: id, audioChunk: %{audioContent: Base.encode64(@pcm)}}})
    credit(session, request)
    refute_received {:vxpipe_tts_timing, ^session, ^request, _}

    deliver(peer, %{
      result: %{
        contextId: id,
        timestampInfo: %{
          wordAlignment: %{
            words: ["One", "two"],
            wordStartTimeSeconds: [0, 0.12],
            wordEndTimeSeconds: [0.06, 0.18]
          }
        }
      }
    })

    evidence = timing(session, request, :word)
    interrupt(session, request, evidence)
    assert %{"cancelContext" => %{}, "contextId" => ^id} = frame(peer)
    deliver(peer, %{result: %{contextId: id, contextClosed: %{}}})
    check_usage(event(session, :cancelled), request, :inworld, "inworld-tts-2")
    assert :ok = Session.close(session)
  end

  for enabled <- [true, false] do
    @tag boundaries: enabled
    test "AssemblyAI preserves playback after flush completion with boundaries #{enabled}", ctx do
      {session, peer, request} = start(AssemblyAI.TTSSession, [voice: "aai-kyla"], ctx.boundaries)
      assert %{"type" => "Generate", "text" => @text} = frame(peer)
      assert %{"type" => "Flush"} = frame(peer)
      deliver(peer, %{type: "Audio", flush_id: 0, audio: Base.encode64(@pcm)})
      credit(session, request)
      deliver(peer, %{type: "FlushDone", flush_id: 0})
      check_usage(event(session, :completed), request, :assemblyai, "assemblyai-tts-1")

      if ctx.boundaries do
        deliver(peer, %{
          type: "WordBoundaries",
          flush_id: 0,
          audio_start_ms: 500,
          words: [%{word: "One", start: 500, end: 560}, %{word: "two", start: 620, end: 680}]
        })

        interrupt(session, request, timing(session, request, :word))
      else
        refute_received {:vxpipe_tts_timing, ^session, ^request, _}
        interrupt(session, request, nil)
      end

      assert :ok = Session.close(session)
      refute_received {:vxpipe_speech, %Event{session: ^session, request_ref: ^request}}
    end
  end

  defp start(provider, options, boundaries \\ nil) do
    server = start_supervised!({Server, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    private = private(provider, options, Server.endpoint(server))

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: provider,
               options: options,
               private: private,
               usage: true
             )

    assert_receive {:speech_wire_connected, peer}, 1_000

    if is_boolean(boundaries) do
      deliver(peer, %{
        type: "Begin",
        configuration: %{
          model: "assemblyai-tts-1",
          encoding: "pcm_s16le",
          sample_rate: 16_000,
          word_boundaries: boundaries
        }
      })
    end

    event(session, :ready)
    assert {:ok, %{ref: request}} = Session.speak(session, @text)
    assert %Event{request_ref: ^request} = event(session, :input_submitted)
    {session, peer, request}
  end

  defp private(AssemblyAI.TTSSession, options, endpoint) do
    {:ok, config} = AssemblyAI.TTS.new([api_key: "fixture"] ++ options)
    [config: %{config | endpoint: endpoint}]
  end

  defp private(Soniox.TTSSession, options, endpoint) do
    {:ok, config} = Soniox.TTS.new([api_key: "fixture", region: "eu"] ++ options)
    [config: %{config | endpoint: endpoint}]
  end

  defp private(Inworld.TTSSession, options, endpoint) do
    {:ok, config} = Inworld.TTS.new([api_key: "Zml4dHVyZQ=="] ++ options)
    [config: config, wire_module: __MODULE__, wire_options: [endpoint: endpoint]]
  end

  # Inworld pins the vendor URL in its protocol. Substitute just the loopback address.
  def accepts?(provider), do: provider == Inworld.TTSSession
  defdelegate close(socket, goodbye), to: ContextTTSSocket
  defdelegate send_control(socket, message), to: ContextTTSSocket

  def start_link(options) do
    endpoint = options |> Keyword.fetch!(:transport_options) |> Keyword.fetch!(:endpoint)

    options
    |> Keyword.update!(:connection, &%{&1 | url: endpoint})
    |> Keyword.put(:transport_options, [])
    |> ContextTTSSocket.start_link()
  end

  defp timing(session, request, basis) do
    assert_receive {:vxpipe_tts_timing, ^session, ^request, {^basis, _} = evidence}, 1_000
    PlaybackText.add(nil, evidence)
  end

  defp interrupt(session, request, timing) do
    assert {:ok, ticket} = Session.fence_output(session, request)
    assert {:error, :invalid_playback} = Session.cancel(session, ticket, 201)
    assert {:ok, playback} = Session.cancel(session, ticket, 100)
    assert playback.request_played_ms == 100
    cut = PlaybackText.cut(timing, @text, playback.request_played_ms)
    if timing, do: assert(match?({:cut, "One", _}, cut)), else: assert(cut == :no_cut)
  end

  defp credit(session, request) do
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^request, payload: @pcm} = audio},
                   1_000

    assert :ok = Session.validate_audio(session, audio)
    assert :ok = Session.ack_audio(session, audio)
  end

  defp check_usage(%Event{usage: usage} = event, request, host, model) do
    assert event.request_ref == request
    assert usage.usage_identity.provider == host
    assert usage.usage_identity.model == model
    assert usage.generated_bytes == 6_400
    assert usage.input_characters == 7
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1_000
    assert :ok = Session.ack(session, event)
    event
  end

  defp deliver(peer, payload), do: send(peer, {:send, [text: JSON.encode!(payload)]})

  defp frame(peer) do
    assert_receive {:speech_wire_frame, ^peer, :text, payload}, 1_000
    JSON.decode!(payload)
  end
end

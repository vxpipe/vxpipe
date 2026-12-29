defmodule Vxpipe.CallEngine.Integration.MiniMaxTextToSpeechTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.{LiveMiniMaxProbe, LiveTTSProfile}
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session, Socket}
  alias Vxpipe.Providers.MiniMax.{TTS, TTSSession}

  @moduletag :integration
  @moduletag :live_minimax
  @moduletag :capture_log
  @moduletag timeout: 60_000

  test "an interrupted international synthesis is followed by credited mono PCM" do
    {config, options, descriptor} =
      LiveTTSProfile.prepare(:minimax, TTS, TTSSession,
        api_key: System.fetch_env!("MINIMAX_API_KEY")
      )

    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: TTSSession,
               options: options,
               private: [config: config]
             )

    assert_receive {:vxpipe_speech,
                    %Event{session: ^session, kind: :ready, readiness: :initialized} = ready},
                   5_000

    assert :ok = Session.ack(session, ready)
    assert {:ok, ^descriptor} = Session.describe(session)

    Vxpipe.CallEngine.LiveTTSCancellation.check(session)

    for phrase <- ["Hello from Vxpipe.", "One more phrase."] do
      assert {:ok, %{ref: request} = playback} = Session.speak(session, phrase)
      deadline = System.monotonic_time(:millisecond) + 30_000
      bytes = await_completion(session, request, deadline, 0)
      assert bytes > 0
      assert :ok = Session.settle_output(session, playback, div(bytes, 48))
    end

    assert :ok = Session.close(session)
  end

  test "international endpoint reports the negotiated PCM format and supplies audio before finish" do
    {config, _, _} =
      LiveTTSProfile.prepare(:minimax, TTS, TTSSession,
        api_key: System.fetch_env!("MINIMAX_API_KEY")
      )

    options = [
      connect_mode: :deferred,
      connection: %{
        url: config.endpoint,
        headers: [{"authorization", "Bearer " <> config.api_key}]
      },
      transport_options: []
    ]

    socket =
      start_supervised!(%{
        id: :probe,
        start:
          {Socket, :start_link,
           [options, LiveMiniMaxProbe, LiveMiniMaxProbe.new(self(), config.sample_rate)]},
        restart: :temporary
      })

    assert "connected_success" = probe_event(10_000)
    :ok = Socket.send_frame(socket, {:text, JSON.encode!(TTS.start_message(config))})
    assert "task_started" = probe_event(10_000)
    started = System.monotonic_time(:millisecond)

    :ok =
      Socket.send_frame(
        socket,
        {:text, JSON.encode!(%{event: "task_continue", text: "Hello from Vxpipe."})}
      )

    assert {:audio, bytes, at, format} = probe_event(20_000)
    assert bytes > 0 and rem(bytes, 2) == 0
    elapsed = at - started

    assert %{
             "audio_format" => "pcm",
             "audio_channel" => 1,
             "audio_sample_rate" => 24_000
           } = format

    :ok = Socket.send_frame(socket, {:text, ~s({"event":"task_finish"})})
    assert "task_finished" = probe_event(10_000)

    IO.puts(
      "MiniMax international speech-2.8-turbo: first PCM in #{elapsed} ms, #{bytes} bytes, mono PCM 24000 Hz"
    )
  end

  defp probe_event(timeout) do
    receive do
      {:probe_event, event} -> event
      {:probe_failed, status} -> flunk("MiniMax probe failed (status: #{status})")
    after
      timeout -> flunk("MiniMax did not respond before the deadline")
    end
  end

  defp await_completion(session, request, deadline, bytes) do
    remaining = deadline - System.monotonic_time(:millisecond)
    assert remaining > 0, "MiniMax synthesis exceeded its deadline"

    receive do
      {:vxpipe_speech_audio,
       %Audio{session: ^session, request_ref: ^request, payload: pcm} = audio} ->
        assert byte_size(pcm) > 0 and rem(byte_size(pcm), 2) == 0

        assert bytes + byte_size(pcm) <= 24_000 * 2 * 10,
               "short phrase exceeded ten seconds of PCM"

        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)
        await_completion(session, request, deadline, bytes + byte_size(pcm))

      {:vxpipe_speech,
       %Event{session: ^session, request_ref: ^request, kind: :input_submitted} = event} ->
        assert :ok = Session.ack(session, event)
        await_completion(session, request, deadline, bytes)

      {:vxpipe_speech, %Event{session: ^session, request_ref: ^request, kind: :completed} = event} ->
        assert :ok = Session.ack(session, event)
        bytes

      {:vxpipe_speech_closed, ^session, _reason} ->
        flunk("MiniMax session closed before synthesis completion")
    after
      remaining -> flunk("MiniMax synthesis did not complete")
    end
  end
end

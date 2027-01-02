defmodule Vxpipe.Providers.AudioEncodingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Providers.ElevenLabs.{ScribeSocket, ScribeTurn}
  alias Vxpipe.Providers.Google.{STSCommands, STSSession, STSSocket, STTSession, STTSocket}

  @encoders [{Base, :encode64, 1}, {JSON, :encode!, 1}]

  setup do
    socket = start_supervised!({Vxpipe.CallEngine.TestAudioSocket, self()})
    trace = :trace.session_create(__MODULE__, self(), [])
    on_exit(fn -> :trace.session_destroy(trace) end)

    # Per-process counters omit payloads and ignore encoders in other tests.
    for {module, _, _} = encoder <- @encoders do
      Code.ensure_loaded!(module)
      1 = :trace.function(trace, encoder, true, [:call_memory])
    end

    1 = :trace.process(trace, self(), true, [:call])
    %{trace: trace, socket: socket}
  end

  test "malformed PCM never reaches the wire or the renewal buffer", %{
    socket: socket,
    trace: trace
  } do
    turn = ScribeTurn.new(make_ref())
    stt = %STTSession{ready?: true, wire_module: __MODULE__, wire: socket}
    renewing = %{stt | renewal: :draining}
    sts = %STSSession{ready?: true, wire_module: __MODULE__, wire: socket}

    for audio <- [nil, <<>>, <<0::15>>, <<0, 0, 0>>, :binary.copy(<<0, 0>>, 16_001)] do
      command = {:push_audio, audio}
      assert {:error, :invalid_audio} = ScribeTurn.push_audio(turn, audio)
      assert {:reply, {:error, :session_failed}, ^stt} = STTSession.handle_call(command, nil, stt)

      assert {:reply, {:error, :session_failed}, ^renewing} =
               STTSession.handle_call(command, nil, renewing)

      assert {:reply, {:error, :session_failed}, ^sts} = STSCommands.execute(command, sts)

      for module <- [ScribeSocket, STTSocket, STSSocket] do
        assert {:error, :invalid_audio} = module.send_audio(socket, audio)
      end
    end

    assert_encodings(trace, 0)
  end

  def send_audio(_socket, _audio), do: flunk("invalid PCM reached the wire")

  test "Scribe encodes only the pieces sent on each side of a commit", %{
    socket: socket,
    trace: trace
  } do
    turn = ScribeTurn.new(make_ref(), 640_000 - 2)

    assert {:ok, turn, [{:audio, <<1, 0>> = head}, :commit]} =
             ScribeTurn.push_audio(turn, <<1, 0, 2, 0>>)

    assert :ok = ScribeSocket.send_audio(socket, head)
    assert_received {:frame, first, {:audio_samples, 1}}
    assert %{"audio_base_64" => "AQA=", "commit" => false} = JSON.decode!(first)
    assert_encodings(trace, 1)

    assert {:ok, _, [{:transcript, _, _}, {:audio, <<2, 0>> = tail}]} =
             ScribeTurn.committed(turn, "first")

    assert :ok = ScribeSocket.send_audio(socket, tail)
    assert_received {:frame, second, {:audio_samples, 1}}
    assert %{"audio_base_64" => "AgA=", "commit" => false} = JSON.decode!(second)
    assert_encodings(trace, 2)
  end

  test "Gemini STT encodes ready input once and marks the send unconfirmed", %{
    socket: socket,
    trace: trace
  } do
    state = %STTSession{ready?: true, wire_module: STTSocket, wire: socket}

    assert {:reply, :ok, %{unconfirmed?: true}} =
             STTSession.handle_call({:push_audio, <<1, 0>>}, nil, state)

    assert_google_audio("AQA=")
    assert_encodings(trace, 1)
  end

  test "Gemini STT waits for setup before encoding buffered inputs in order", %{
    socket: socket,
    trace: trace
  } do
    state = %STTSession{
      ready?: true,
      renewal: :configuring,
      setup_timer: make_ref(),
      wire_module: STTSocket,
      wire: socket
    }

    assert {:reply, :ok, state} = STTSession.handle_call({:push_audio, <<1, 0>>}, nil, state)
    assert {:reply, :ok, state} = STTSession.handle_call({:push_audio, <<2, 0>>}, nil, state)
    refute state.unconfirmed?
    assert_encodings(trace, 0)

    ready = {:vxpipe_stt_transport, socket, {:message, ~s({"setupComplete":{}})}}

    assert {:noreply, %{unconfirmed?: true, buffered_bytes: 0}} =
             STTSession.handle_info(ready, state)

    assert_google_audio("AQA=")
    assert_google_audio("AgA=")
    assert_encodings(trace, 2)
  end

  test "Gemini STS encodes accepted audio once", %{socket: socket, trace: trace} do
    state = %STSSession{ready?: true, wire_module: STSSocket, wire: socket}

    assert {:reply, :ok, %{awaiting_model_activity?: true}} =
             STSCommands.execute({:push_audio, <<1, 0>>}, state)

    assert_google_audio("AQA=")
    assert_encodings(trace, 1)
  end

  defp assert_google_audio(data) do
    assert_received {:frame, payload, nil}

    assert JSON.decode!(payload) == %{
             "realtimeInput" => %{
               "audio" => %{"data" => data, "mimeType" => "audio/pcm;rate=16000"}
             }
           }
  end

  defp assert_encodings(trace, count) do
    refute_received {:frame, _, _}

    for encoder <- @encoders do
      {:call_memory, counters} = :trace.info(trace, encoder, :call_memory)
      calls = Enum.sum_by(counters, fn {_pid, calls, _words} -> calls end)
      assert calls == count, "expected #{count} calls to #{inspect(encoder)}, got #{calls}"
    end
  end
end

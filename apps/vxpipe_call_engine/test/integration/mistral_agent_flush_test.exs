defmodule Vxpipe.CallEngine.Integration.MistralAgentFlushTest do
  use ExUnit.Case, async: false
  alias Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.Providers.Deepgram.LiveFixture
  alias Vxpipe.Providers.Mistral.{STT, STTSocket}

  @moduletag :live_providers
  @moduletag :live_mistral
  @moduletag :capture_log
  @moduletag timeout: 30_000
  @model "voxtral-mini-transcribe-realtime-3-1"

  @tag :live_mistral_agent_flush
  test "Voxtral Realtime 3.1 flushes two recorded phrases on one wire without turn detection" do
    # Read both existing samples before opening the only connection.
    first = File.read!(LiveFixture.pcm_path())
    second = File.read!(LiveFixture.short_pcm_path())
    {:ok, config} = STT.new(api_key: System.fetch_env!("MISTRAL_API_KEY"), language: "en")
    # Pin this capability probe separately from the installed catalog.
    connection = %{
      STT.connection_options(config)
      | url: config.endpoint <> "?" <> URI.encode_query(model: @model)
    }

    opts = [owner: self(), connection: connection, transport_options: []]

    socket =
      start_supervised!(%{
        id: :probe,
        start: {STTSocket, :start_link, [opts]},
        restart: :temporary
      })

    assert %{"type" => "session.created"} = packet(socket)
    settings = Map.delete(STT.session_settings(config), "turn_detection")
    assert :ok = STTSocket.configure(socket, settings)
    assert %{"type" => "session.updated", "session" => applied} = packet(socket)
    assert Map.take(applied, Map.keys(settings)) == settings
    assert is_nil(applied["turn_detection"])

    assert recognize(socket, first) == ~w(the final word is telescope)
    assert recognize(socket, second) == ~w(yes)
  end

  defp recognize(socket, pcm) do
    send(self(), {:frame, pcm})
    submit(socket)

    assert :ok =
             Socket.send_frame(socket, {:text, JSON.encode!(%{type: "input_audio.flush_now"})})

    drain(socket, "", System.monotonic_time(:millisecond) + 5_000)
  end

  defp submit(socket) do
    receive do
      {:frame, <<>>} ->
        :ok

      {:frame, pcm} ->
        size = min(3200, byte_size(pcm))
        <<chunk::binary-size(^size), rest::binary>> = pcm
        assert :ok = STTSocket.send_audio(socket, chunk)
        Process.send_after(self(), {:frame, rest}, div(size, 32))
        submit(socket)
    after
      1_000 -> flunk("audio pacing timed out")
    end
  end

  defp drain(socket, text, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    assert remaining > 0

    case packet(socket, remaining) do
      %{"type" => "transcription.text.delta", "text" => delta} when is_binary(delta) ->
        drain(socket, text <> delta, deadline)

      %{"type" => "transcription.flush_done"} ->
        text |> String.downcase() |> String.split(~r/[^a-z]+/, trim: true)

      %{"type" => "transcription.done"} ->
        flunk("session closed instead of flushing")

      _ ->
        flunk("unexpected transcription response")
    end
  end

  defp packet(socket, timeout \\ 5_000) do
    receive do
      {:vxpipe_stt_transport, ^socket, {:message, payload}} ->
        case JSON.decode(payload) do
          {:ok, %{"type" => "error", "error" => %{"message" => message}}}
          when is_binary(message) ->
            if String.contains?(message, "flush_now"), do: flunk("provider rejected flush_now")
            flunk("provider rejected the session")

          {:ok, %{"type" => _} = packet} ->
            packet

          _ ->
            flunk("unexpected transcription packet")
        end

      {:vxpipe_stt_transport, ^socket, _} ->
        flunk("socket closed before flush")
    after
      timeout -> flunk("missing Voxtral acknowledgement")
    end
  end
end

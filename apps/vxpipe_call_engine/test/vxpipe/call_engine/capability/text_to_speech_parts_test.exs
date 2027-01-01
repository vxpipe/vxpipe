defmodule Vxpipe.CallEngine.Capability.TextToSpeechPartsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Capability.TextToSpeech
  alias Vxpipe.CallEngine.Capability.TextToSpeech.Tree
  alias Vxpipe.CallEngine.Speech.PrivateInit
  alias Vxpipe.CallEngine.TestAudioOutputSink, as: Sink
  alias Vxpipe.CallEngine.TestTTSHTTPServer, as: Server
  alias Vxpipe.CallEngine.TextToSpeechRequest
  alias Vxpipe.CallEngine.Usage.ProviderContext
  alias Vxpipe.Providers.Google.{TTS, TTSSession}

  @moduletag :capture_log
  @model "gemini-3.1-flash-tts-preview"

  setup context do
    pcm = :binary.copy(<<1, 0>>, 480)

    stream =
      Enum.map(
        [
          %{
            event_type: "step.delta",
            delta: %{type: "audio", data: Base.encode64(pcm), mime_type: "audio/l16"}
          },
          %{event_type: "interaction.completed", interaction: %{status: "completed"}}
        ],
        &("data: " <> JSON.encode!(&1) <> "\n\n")
      )

    stream =
      if context[:fail_second] do
        attempts = :atomics.new(1, [])

        Stream.flat_map([:respond], fn _ ->
          case :atomics.add_get(attempts, 1, 1) do
            1 -> stream
            _ -> ["data: invalid\n\n"]
          end
        end)
      else
        stream
      end

    server =
      start_supervised!(
        {Server,
         owner: self(),
         check_headers: %{"x-goog-api-key" => ["offline"]},
         type: "text/event-stream",
         chunks: stream}
      )

    options = [model: @model, voice: "Kore"]
    {:ok, config} = TTS.new([api_key: "offline"] ++ options)
    {:ok, init} = PrivateInit.open([config: %{config | endpoint: Server.endpoint(server)}], 5_000)
    {:ok, provider} = ProviderContext.new(name: "google", integration_id: "test", model: @model)

    tree =
      try do
        start_supervised!(
          {Tree,
           owner: self(),
           participant_id: "agent-semantic",
           provider: {TTSSession, options},
           provider_private: init,
           maximum_requests: 1,
           output_request_timeout: Map.get(context, :output_request_timeout, 4_000),
           usage: [call_id: "test", provider: provider],
           name: {:via, Registry, {Vxpipe.CallEngine.RoomRegistry, {__MODULE__, self()}}}}
        )
      after
        PrivateInit.close(init)
      end

    capability = Tree.capability(tree)
    assert {:ok, _, :ready} = await_ready(capability)
    %{capability: capability, sink: start_supervised!({Sink, observer: self()})}
  end

  for {case_name, text, count} <- [
        {"fitting", String.duplicate("a", 1_000), 1},
        {"model-limited", String.duplicate("a", 1_001), 2},
        {"session-limited", String.duplicate("界", 1_366), 2}
      ] do
    @tag text: text, count: count
    test "a #{case_name} sentence has one playback and charges only the submitted parts", %{
      capability: capability,
      sink: sink,
      text: text,
      count: count
    } do
      request = request(text, sink)
      assert :ok = TextToSpeech.synthesize(capability, request)

      results =
        for number <- 1..count do
          {part, turn} = receive_part(sink)
          assert :ok = Sink.playback_started(sink)

          if number == 1,
            do: assert_receive({:vxpipe_tts_playback, ^capability, ^request, :started}, 1_000)

          refute_received {:vxpipe_tts_playback, ^capability, ^request, :completed}
          refute_received {:tts_http_request, _, _, _, _}
          assert :ok = Sink.settle_playback(sink, turn, 20)
          assert_receive {:vxpipe_usage_observations, ^capability, observations}, 1_000
          charge = Enum.find(observations, &(&1.measurement.component == "input_characters"))
          assert charge.outcome == :succeeded
          assert charge.measurement.quantity == String.length(part)
          {part, charge.attempt_id}
        end

      assert Enum.map_join(results, &elem(&1, 0)) == text
      assert length(Enum.uniq_by(results, &elem(&1, 1))) == count
      assert_receive {:vxpipe_tts_playback, ^capability, ^request, :completed}, 1_000
      refute_received {:vxpipe_tts_playback, ^capability, ^request, _}
      refute_received {:tts_http_request, _, _, _, _}
    end
  end

  test "an interruption keeps confirmed text and discards the rest of the same sentence", %{
    capability: capability,
    sink: sink
  } do
    prefix = String.duplicate("hello ", 150)
    text = prefix <> String.duplicate("world ", 300)
    request = request(text, sink)
    assert :ok = TextToSpeech.synthesize(capability, request)
    {part, turn} = receive_part(sink)
    assert String.ends_with?(part, " ")
    assert :ok = Sink.settle_playback(sink, turn, 20)
    {_, next} = receive_part(sink)
    refute turn == next
    send(capability, {:vxpipe_audio_playback, sink, turn, {:completed, 20}})
    _ = :sys.get_state(capability)
    assert {:ok, [{^request, 20, {:cut, heard, :playback}}]} = TextToSpeech.interrupt(capability)
    assert heard == String.trim_trailing(part)
    assert :ok = TextToSpeech.synthesize(capability, request("New.", sink))
    assert {"New.", "long"} = receive_part(sink)
    refute_received {:vxpipe_tts_playback, ^capability, ^request, :completed}
  end

  test "an impossible later grapheme rejects the whole request and keeps the session usable", %{
    capability: capability,
    sink: sink
  } do
    text = "This cannot be submitted. " <> "x" <> String.duplicate("\u0301", 2_001)
    assert {:error, :invalid_request} = TextToSpeech.synthesize(capability, request(text, sink))
    assert :ok = TextToSpeech.synthesize(capability, request("Valid.", sink))
    assert {"Valid.", "long"} = receive_part(sink)
  end

  test "an active and queued sentence keep text private and each take one slot", %{
    capability: capability,
    sink: sink
  } do
    active = request(String.duplicate("private phrase ", 180), sink)
    queued = %{request(String.duplicate("queued phrase ", 110), sink) | correlation_id: "queued"}
    assert :ok = TextToSpeech.synthesize(capability, active)
    {_, first} = receive_part(sink)
    assert :ok = Sink.settle_playback(sink, first, 20)
    {_, second} = receive_part(sink)
    assert :ok = TextToSpeech.synthesize(capability, queued)
    assert {:error, :queue_full} = TextToSpeech.synthesize(capability, request("Overflow.", sink))
    status = inspect(:sys.get_state(capability), limit: :infinity)
    refute String.contains?(status, ["private phrase", "queued phrase"])
    assert {:ok, [{^queued, 0}]} = TextToSpeech.interrupt(capability, [queued])
    assert :ok = Sink.settle_playback(sink, second, 20)
    {_, third} = receive_part(sink)
    assert :ok = Sink.settle_playback(sink, third, 20)
    assert_receive {:vxpipe_tts_playback, ^capability, ^active, :completed}, 1_000
    assert :ok = TextToSpeech.synthesize(capability, request("Next.", sink))
    assert {"Next.", "long"} = receive_part(sink)
  end

  @tag output_request_timeout: 100
  test "a failed sink interrupt keeps the earlier completed part once", %{
    capability: capability,
    sink: sink
  } do
    request = request(String.duplicate("part ", 450), sink)
    monitor = Process.monitor(capability)
    assert :ok = TextToSpeech.synthesize(capability, request)
    {first, turn} = receive_part(sink)
    assert :ok = Sink.settle_playback(sink, turn, 20)
    {_, _} = receive_part(sink)

    :ok = :sys.suspend(sink)

    try do
      assert {:error, :unavailable} = TextToSpeech.interrupt(capability)
      assert_receive {:DOWN, ^monitor, :process, ^capability, :audio_output_failed}, 1_000
      assert_received {:vxpipe_tts_partial, ^capability, ^request, {:cut, text, :playback}}
      assert text == String.trim_trailing(first)
      refute_received {:vxpipe_tts_partial, _, _, _}
      refute_received {:tts_http_request, _, _, _, _}
    after
      :ok = :sys.resume(sink)
    end
  end

  @tag :fail_second
  test "a later failure reports only the played prefix before the capability goes away", %{
    capability: capability,
    sink: sink
  } do
    request = request(String.duplicate("part ", 450), sink)
    monitor = Process.monitor(capability)
    assert :ok = TextToSpeech.synthesize(capability, request)
    {first, turn} = receive_part(sink)
    assert :ok = Sink.settle_playback(sink, turn, 20)
    assert_receive {:tts_http_request, _, _, :matched, _}, 1_000
    assert_receive {:vxpipe_tts_partial, ^capability, ^request, {:cut, text, :playback}}, 1_000
    assert text == String.trim_trailing(first)
    assert_receive {:vxpipe_tts_unavailable, ^capability, _}
    assert_receive {:DOWN, ^monitor, :process, ^capability, _}, 1_000
    refute_received {:tts_http_request, _, _, _, _}
    refute_received {:vxpipe_tts_playback, ^capability, ^request, :completed}
  end

  defp receive_part(sink) do
    assert_receive {:tts_http_request, _, _, :matched, %{"input" => part}}, 1_000
    assert :ok = TTS.validate_text(part)
    assert_receive {:test_audio_output, ^sink, _}, 1_000
    assert_receive {:test_audio_output_finish, ^sink, turn}, 1_000
    {part, turn}
  end

  defp await_ready(capability) do
    case TextToSpeech.readiness(capability) do
      {:ok, _resource, :preparing} ->
        _ = :sys.get_state(capability)
        await_ready(capability)

      result ->
        result
    end
  end

  defp request(text, sink) do
    %TextToSpeechRequest{
      tenant_id: "tenant-test",
      room_id: "room-test",
      incarnation_id: "incarnation-test",
      participant_id: "agent-semantic",
      source_participant_id: "human-test",
      connection_id: "connection-test",
      command_id: "command-test",
      correlation_id: "long",
      output_id: "output-test",
      text: text,
      output_sink: sink
    }
  end
end

defmodule Vxpipe.CallEngine.Capability.GoogleDuplexEvidenceTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech
  alias Vxpipe.CallEngine.Speech.PrivateInit
  alias Vxpipe.CallEngine.Speech.TwoWayObservations, as: Observations
  alias Vxpipe.CallEngine.TestAudioOutputSink, as: Sink
  alias Vxpipe.CallEngine.TestGoogleSTSTransport, as: Wire
  alias Vxpipe.Providers.Google.{Duplex, DuplexSession}
  @model "gemini-live-duplex-1"
  @tone :binary.copy(<<0, 16>>, 480)
  @gap :binary.copy(<<0, 0>>, 19_200)

  setup do
    owner = self()
    responder = start_supervised!({Task, fn -> observe(owner) end})

    tool = %{
      "name" => "lookup",
      "description" => "Look up",
      "parametersJsonSchema" => %{"type" => "object", "properties" => %{}}
    }

    {:ok, config} = Duplex.new(api_key: "test-key", tools: [tool])

    {:ok, private} =
      PrivateInit.open(
        [config: config, wire_module: Wire, wire_options: [observer: responder]],
        5_000
      )

    sink = start_supervised!({Sink, observer: owner})

    tree =
      start_supervised!(
        {SpeechToSpeech.Tree,
         owner: owner,
         agent_id: "agent",
         human_id: "caller",
         provider: {DuplexSession, []},
         provider_private: private,
         sink: sink,
         frame_identity: %{},
         caller_source: :sts,
         usage_context: Observations.context(),
         room_format: %{sample_rate: 48_000, frame_samples: 960, channels: 1}}
      )

    capability = SpeechToSpeech.Tree.capability(tree)

    assert_receive {:interaction, wire,
                    %{"event_type" => "interaction.create", "model" => @model}},
                   1_000

    deliver(wire, "interaction.created", %{"interaction_id" => "test-interaction"})
    assert_receive {:vxpipe_sts_ready, ^capability}, 1_000
    {:ok, wire: wire, capability: capability, sink: sink}
  end

  test "replayed and lower totals after a clean reattach cannot charge the same audio twice", %{
    wire: first,
    capability: capability
  } do
    status(first, 2)
    assert_receive {:vxpipe_usage_observations, ^capability, [initial]}, 1_000
    voice(initial, 2_000)
    deliver(first, "interaction.requires_reconnection", %{})
    Wire.peer_close(first, :normal_or_no_status, "")

    assert_receive {:interaction, next,
                    %{"event_type" => "interaction.connect", "id" => "test-interaction"}},
                   1_000

    assert next != first
    deliver(next, "interaction.connected", %{})
    for amount <- [2, 1, 2.25], do: status(next, amount)
    assert_receive {:vxpipe_usage_observations, ^capability, [delta]}, 1_000
    voice(delta, 250)
    assert [final] = SpeechToSpeech.finish_usage(capability)
    assert_receive {:interaction, ^next, %{"event_type" => "interaction.complete"}}, 1_000
    voice(final, 250)
    assert 3 == MapSet.size(MapSet.new([initial, delta, final], & &1.id))
    assert [] == SpeechToSpeech.finish_usage(capability)
    refute_received {:vxpipe_usage_observations, ^capability, _}
    refute_received {:interaction, _, _}
    refute_received {:vxpipe_sts_ready, ^capability}
  end

  test "mute preserves an outstanding tool on the same connection without cancellation", %{
    wire: wire,
    capability: capability
  } do
    assert :ok = SpeechToSpeech.push_audio(capability, "caller", <<1, 0>>)
    call = %{"call_id" => "request-1", "name" => "lookup", "arguments" => %{}}
    deliver(wire, "function_call", call)

    assert_receive {:vxpipe_sts_tool_event, ^capability, "agent",
                    %{event: %{kind: :tool_call, call_ref: ref}}},
                   1_000

    assert :ok = SpeechToSpeech.hold(capability)
    deliver(wire, "function_call", call)
    status(wire, 1)
    assert_receive {:vxpipe_usage_observations, ^capability, [tick]}, 1_000
    voice(tick, 1_000)
    assert :ok = SpeechToSpeech.release(capability)
    assert :ok = SpeechToSpeech.send_tool_result(capability, ref, %{"value" => 1})

    assert_receive {:interaction, ^wire,
                    %{
                      "event_type" => "function_result",
                      "call_id" => "request-1",
                      "result" => %{"value" => 1}
                    }},
                   1_000

    refute_received {:vxpipe_sts_tool_event, ^capability, _, _}
    refute_received {:interaction, _, _}
  end

  for mode <- [:full, :partial, :interrupt] do
    @tag mode: mode
    test "#{mode} burst produces one local duration separate from provider time", %{
      mode: mode,
      wire: wire,
      capability: capability,
      sink: sink
    } do
      assert :ok = SpeechToSpeech.push_audio(capability, "caller", :binary.copy(<<1, 0>>, 320))
      audio(wire, @tone)
      assert_receive {:vxpipe_sts_turn_started, ^capability, "agent", turn, _}, 1_000
      assert_receive {:test_audio_output, ^sink, first}, 1_000
      assert first.payload == :binary.copy(<<0, 16>>, 960)

      deliver(wire, "output.transcript.start", %{"source" => "model", "transcript_id" => "answer"})

      deliver(wire, "output.transcript.delta", %{
        "transcript_id" => "answer",
        "transcription_type" => "final",
        "text" => "Hello"
      })

      deliver(wire, "output.transcript.stop", %{"transcript_id" => "answer"})

      deliver(wire, "output.transcript.start", %{"source" => "user", "transcript_id" => "overlap"})

      deliver(wire, "output.transcript.delta", %{
        "transcript_id" => "overlap",
        "transcription_type" => "final",
        "text" => "Wait"
      })

      deliver(wire, "output.transcript.stop", %{"transcript_id" => "overlap"})

      assert_receive {:vxpipe_sts_input_event, ^capability,
                      %{event: %{kind: :input_transcript, text: "Wait", final: true}}},
                     1_000

      refute_received {:vxpipe_sts_interrupted, ^capability, _, ^turn, _, _, _}
      audio(wire, @tone)
      assert_receive {:test_audio_output, ^sink, second}, 1_000
      assert second.correlation_id == first.correlation_id
      refute_received {:test_audio_output_finish, ^sink, _}
      audio(wire, @gap)
      credit = first.correlation_id
      duration = drain(sink, credit, 40)
      assert duration > 40
      refute_received {:vxpipe_sts_turn_completed, ^capability, _, _, _}
      refute_received {:vxpipe_usage_observations, ^capability, _}

      played = if mode == :full, do: duration, else: 40
      assert :ok = Sink.playback_progress(sink, played, duration)
      outcome = settle(mode, capability, sink, turn, played)
      local = Observations.assert_egress(capability, {"google", @model}, turn, outcome, played)
      send(capability, {:vxpipe_audio_playback, sink, credit, {:completed, duration}})
      status(wire, 2)
      assert_receive {:vxpipe_usage_observations, ^capability, [reported]}, 1_000
      voice(reported, 2_000)
      refute local.attempt_id == reported.attempt_id
      refute_received {:vxpipe_usage_observations, ^capability, _}
      refute_received {:vxpipe_sts_turn_completed, ^capability, _, _, _}
    end
  end

  defp drain(sink, credit, ms) do
    receive do
      {:test_audio_output, ^sink, %{correlation_id: ^credit} = frame} ->
        assert frame.sample_rate == 48_000 and frame.channels == 1
        assert frame.payload == :binary.copy(<<0, 0>>, 960)
        drain(sink, credit, ms + 20)

      {:test_audio_output_finish, ^sink, ^credit} ->
        ms
    after
      1_000 -> flunk("missing burst completion")
    end
  end

  defp settle(:interrupt, capability, _sink, turn, played) do
    assert {:ok, ^played} = SpeechToSpeech.interrupt(capability)

    assert_receive {:vxpipe_sts_interrupted, ^capability, "agent", ^turn, ^played, :no_prefix, _},
                   1_000

    refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, _, _, _, _}
    :cancelled
  end

  defp settle(mode, capability, sink, turn, played) do
    assert :ok = Sink.playback_completed(sink)
    assert_receive {:vxpipe_sts_turn_completed, ^capability, "agent", ^turn, _}, 1_000

    if mode == :full do
      assert_received {:vxpipe_sts_agent_transcript, ^capability, "agent", "Hello", ^turn,
                       ^played, _, _}
    else
      refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, _, _, _, _}
    end

    :succeeded
  end

  defp voice(observation, quantity) do
    assert observation.tenant_id == "tenant"
    assert observation.call_id == "call"
    assert observation.provider.name == "google"
    assert observation.provider.model == @model
    assert observation.capability == :speech_to_speech
    assert observation.outcome == :succeeded

    assert %{
             component: "voice_audio",
             provenance: :provider_reported,
             mode: :delta,
             status: :final,
             quantity: ^quantity,
             unit: :milliseconds
           } = observation.measurement
  end

  defp observe(owner) do
    receive do
      {:test_google_sts_control, wire, json} ->
        message = JSON.decode!(json)

        case message["event_type"] do
          "input.audio.append" ->
            :ok

          "interaction.complete" ->
            send(owner, {:interaction, wire, message})
            deliver(wire, "interaction.completed", %{"usage" => %{"total_audio_seconds" => 2.5}})

          _ ->
            send(owner, {:interaction, wire, message})
        end

        observe(owner)

      {:test_google_sts_started, _, _} ->
        observe(owner)
    end
  end

  defp status(wire, seconds),
    do:
      deliver(wire, "interaction.status_update", %{
        "status" => "idle",
        "usage" => %{"total_audio_seconds" => seconds}
      })

  defp audio(wire, pcm), do: deliver(wire, "output.audio.append", %{"data" => Base.encode64(pcm)})

  defp deliver(wire, type, fields),
    do: Wire.deliver_sync(wire, JSON.encode!(Map.put(fields, "event_type", type)))
end

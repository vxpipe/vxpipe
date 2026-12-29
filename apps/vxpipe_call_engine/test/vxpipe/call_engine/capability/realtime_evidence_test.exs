defmodule Vxpipe.CallEngine.Capability.RealtimeEvidenceTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech
  alias Vxpipe.CallEngine.Speech.PrivateInit
  alias Vxpipe.CallEngine.Speech.TwoWayObservations, as: Observations
  alias Vxpipe.CallEngine.TestAudioOutputSink
  alias Vxpipe.CallEngine.TestElevenLabsRealtimeAPI, as: API
  alias Vxpipe.CallEngine.TestElevenLabsRealtimeTransport, as: Wire
  alias Vxpipe.Providers.ElevenLabs.{Realtime, RealtimeSession}

  for id <- ~w(eleven_realtime_v1_mini eleven_realtime_v1_max) do
    describe id do
      @describetag model: id, provider: "elevenlabs", session: RealtimeSession, codec: Realtime

      test "partial playback cannot turn an untimed final into heard speech", ctx do
        %{capability: capability, sink: sink} = conversation = start_controller(ctx)
        turn = speak(conversation, "first")
        credit = finish(conversation, "first", "Hello there")
        assert "Hello there" == :sys.get_state(capability).active_output.pending_text
        assert :ok = TestAudioOutputSink.playback_progress(sink, 20, 40)
        assert {:ok, 20} = SpeechToSpeech.interrupt(capability)

        assert_receive {:vxpipe_sts_interrupted, ^capability, "agent", ^turn, 20, :no_prefix, _},
                       1_000

        Observations.assert_egress(capability, {ctx.provider, ctx.model}, turn, :cancelled, 20)
        stale_completion(conversation, credit, turn)
      end

      test "a fully played reply publishes the final and meters the confirmed duration once",
           ctx do
        conversation = start_controller(ctx)
        complete(conversation, ctx, "first")
      end

      test "targeted cancellation fences a late tail before the next response", ctx do
        %{capability: capability, wire: wire} = conversation = start_controller(ctx)
        turn = speak(conversation, "first")
        assert {:ok, 0} = SpeechToSpeech.interrupt(capability)

        assert_receive {:realtime_sent, ^wire,
                        %{"type" => "response.cancel", "response_id" => "first"}},
                       1000

        assert_receive {:vxpipe_sts_interrupted, ^capability, "agent", ^turn, 0, :no_prefix, _},
                       1000

        Observations.assert_egress(capability, {ctx.provider, ctx.model}, turn, :cancelled, 0)
        send_audio(wire, "first")
        terminal(wire, "first", "cancelled")
        second = complete(conversation, ctx, "second")
        refute turn == second
        refute_received {:test_audio_output, _, _}
        refute_received {:realtime_sent, ^wire, %{"type" => "response.cancel"}}
        refute_late_events(capability, turn)
      end
    end
  end

  defp complete(%{capability: capability, sink: sink} = conversation, ctx, id) do
    turn = speak(conversation, id)
    credit = finish(conversation, id, "Welcome")
    _ = :sys.get_state(capability)
    refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, ^turn, _, _, _}
    refute_received {:vxpipe_sts_turn_completed, ^capability, _, ^turn, _}
    refute_received {:vxpipe_usage_observations, ^capability, _}
    assert :ok = TestAudioOutputSink.playback_progress(sink, 40, 40)
    assert :ok = TestAudioOutputSink.playback_completed(sink)

    assert_receive {:vxpipe_sts_agent_transcript, ^capability, "agent", "Welcome", ^turn, 40, _,
                    _},
                   1_000

    assert_receive {:vxpipe_sts_turn_completed, ^capability, "agent", ^turn, _}, 1_000
    Observations.assert_egress(capability, {ctx.provider, ctx.model}, turn, :succeeded, 40)
    stale_completion(conversation, credit, turn)
    turn
  end

  defp stale_completion(%{capability: capability, sink: sink}, credit, turn) do
    send(capability, {:vxpipe_audio_playback, sink, credit, {:completed, 40}})
    _ = :sys.get_state(capability)
    assert [] == SpeechToSpeech.finish_usage(capability)
    refute_late_events(capability, turn)
  end

  defp refute_late_events(capability, turn) do
    refute_received {:vxpipe_sts_interrupted, ^capability, _, ^turn, _, _, _}
    refute_received {:vxpipe_usage_observations, ^capability, _}
    refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, ^turn, _, _, _}
    refute_received {:vxpipe_sts_turn_completed, ^capability, _, ^turn, _}
  end

  defp speak(%{capability: capability, wire: wire, sink: sink}, id) do
    assert :ok = SpeechToSpeech.push_text(capability, "synthetic input")

    assert_receive {:realtime_sent, ^wire,
                    %{
                      "type" => "response.create",
                      "response" => %{"metadata" => %{"vxpipe_response" => token}}
                    }},
                   1_000

    Wire.deliver(wire, %{
      "type" => "response.created",
      "response" => %{"id" => id, "metadata" => %{"vxpipe_response" => token}}
    })

    send_audio(wire, id)
    send_audio(wire, id)
    assert_receive {:vxpipe_sts_turn_started, ^capability, "agent", turn, _}, 1_000

    for _ <- 1..2 do
      assert_receive {:test_audio_output, ^sink, frame}, 1_000
      assert frame.sample_rate == 48_000
      assert frame.payload == :binary.copy(sample(id), 960)
    end

    turn
  end

  defp sample("first"), do: <<0, 16>>
  defp sample("second"), do: <<0, 32>>

  defp send_audio(wire, id) do
    Wire.deliver(wire, %{
      "type" => "response.output_audio.delta",
      "response_id" => id,
      "delta" => Base.encode64(:binary.copy(sample(id), 480))
    })
  end

  defp finish(%{wire: wire, sink: sink}, id, text) do
    Wire.deliver(wire, %{
      "type" => "response.output_audio_transcript.done",
      "response_id" => id,
      "transcript" => text
    })

    terminal(wire, id, "completed")
    assert_receive {:test_audio_output_finish, ^sink, credit}, 1_000
    credit
  end

  defp terminal(wire, id, status) do
    Wire.deliver(wire, %{
      "type" => "response.done",
      "response" => %{"id" => id, "status" => status}
    })
  end

  defp start_controller(ctx) do
    sink = start_supervised!({TestAudioOutputSink, observer: self()})
    assert {:ok, config} = ctx.codec.new(api_key: "fixture", model: ctx.model)

    assert {:ok, private} =
             PrivateInit.open(
               [
                 config: config,
                 api_module: API,
                 wire_module: Wire,
                 wire_options: [observer: self()]
               ],
               5000
             )

    tree =
      start_supervised!(
        {SpeechToSpeech.Tree,
         owner: self(),
         agent_id: "agent",
         human_id: "caller",
         provider: {ctx.session, [model: ctx.model]},
         provider_private: private,
         usage_context: Observations.context(),
         room_format: %{sample_rate: 48_000, frame_samples: 960, channels: 1},
         sink: sink,
         frame_identity: %{}}
      )

    capability = SpeechToSpeech.Tree.capability(tree)
    assert_receive {:realtime_wire, wire}, 1000
    Wire.deliver(wire, %{"type" => "session.created", "session" => ctx.codec.session(config)})
    assert_receive {:vxpipe_sts_ready, ^capability}, 1_000
    %{capability: capability, sink: sink, wire: wire}
  end
end

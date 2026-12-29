defmodule Vxpipe.CallEngine.Capability.GPTLiveEvidenceTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech
  alias Vxpipe.CallEngine.MediaPolicy.Effective
  alias Vxpipe.CallEngine.Speech.PrivateInit
  alias Vxpipe.CallEngine.Speech.TwoWayObservations, as: Observations
  alias Vxpipe.CallEngine.TestAudioOutputSink
  alias Vxpipe.CallEngine.TestGPTLiveTransport, as: Wire
  alias Vxpipe.Providers.OpenAI.{GPTLive, GPTLiveSession}

  for {model, default} <- [
        {"gpt-live-1", "gpt-5"},
        {"gpt-live-1.1", "gpt-6-luna"},
        {"gpt-live-1.2", "gpt-6-luna"}
      ] do
    for {options, backend} <- [{[], default}, {[backend_model: "gpt-other"], "gpt-other"}] do
      @tag model: model, options: options, backend: backend
      test "#{model} meters incremental voice and distinct responses from #{backend}", ctx do
        {capability, wire, _sink} = start_controller(ctx.model, ctx.options)

        for seconds <- [1.0, 1.0, 0.8], do: report(wire, seconds)

        delegation(wire, "d1", "r1")
        completion(wire, "d1", "r1", 37, 12)
        completion(wire, "d1", "r1", 37, 12)
        delegation(wire, "d2", "r2")
        completion(wire, "d2", "r2", 53, 8)
        completion(wire, "d1", "r1", 37, 12)
        # The last voice report also fences both immediate and delayed replays.
        report(wire, 1.4)

        first =
          usage(capability, ctx.model, :speech_to_speech, [{"voice_audio", :milliseconds, 1000}])

        one =
          usage(capability, ctx.backend, :model_inference, [
            {"input_tokens", :tokens, 37},
            {"output_tokens", :tokens, 12}
          ])

        two =
          usage(capability, ctx.backend, :model_inference, [
            {"input_tokens", :tokens, 53},
            {"output_tokens", :tokens, 8}
          ])

        delta =
          usage(capability, ctx.model, :speech_to_speech, [{"voice_audio", :milliseconds, 400}])

        assert length(Enum.uniq([first, one, two, delta])) == 4
        assert [] == SpeechToSpeech.finish_usage(capability)
        refute_received {:vxpipe_usage_observations, ^capability, _}
      end
    end

    @tag model: model
    test "#{model} keeps only the played fragment and settles the interrupted turn once", ctx do
      {capability, wire, sink} = start_controller(ctx.model, [])
      assert :ok = SpeechToSpeech.push_audio(capability, "human", <<1, 0>>)

      assert_receive {:test_gpt_live_control, ^wire, %{"type" => "session.input_audio.append"}},
                     1_000

      for {start, stop, text} <- [{0, 20, "Hello"}, {20, 40, " there"}] do
        Wire.deliver_sync(wire, %{
          "type" => "session.output_transcript.delta",
          "start_ms" => start,
          "end_ms" => stop,
          "delta" => text
        })
      end

      pcm = :binary.copy(<<0, 16>>, 960) <> :binary.copy(<<0, 0>>, 960)

      Wire.deliver_sync(wire, %{
        "type" => "session.output_audio.delta",
        "delta" => Base.encode64(pcm)
      })

      assert_receive {:vxpipe_sts_turn_started, ^capability, "agent", turn, _}, 1_000
      assert_receive {:test_audio_output, ^sink, _frame}, 1_000
      assert_receive {:test_audio_output_finish, ^sink, credit}, 1_000

      assert [{20, 40, " there"}, {0, 20, "Hello"}] =
               :sys.get_state(capability).active_output.fragments

      assert :ok = TestAudioOutputSink.playback_progress(sink, 20, 80)
      assert {:ok, 20} = SpeechToSpeech.interrupt(capability)

      assert_receive {:vxpipe_sts_interrupted, ^capability, "agent", ^turn, 20,
                      {:aligned_prefix, "Hello", _}, _},
                     1_000

      Observations.assert_egress(capability, {"openai", ctx.model}, turn, :cancelled, 20)
      send(capability, {:vxpipe_audio_playback, sink, credit, {:completed, 80}})
      assert [] == SpeechToSpeech.finish_usage(capability)
      refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, ^turn, _, _, _}
      refute_received {:vxpipe_sts_turn_completed, ^capability, _, ^turn, _}
      refute_received {:vxpipe_usage_observations, ^capability, _}
    end
  end

  defp usage(capability, model, kind, expected) do
    assert_receive {:vxpipe_usage_observations, ^capability, observations}, 1_000

    assert Enum.map(observations, fn observation ->
             assert observation.tenant_id == "tenant" and observation.call_id == "call"
             assert observation.attribution.participant_id == "agent"
             assert observation.capability == kind
             assert observation.provider.name == "openai"
             assert observation.provider.model == model
             assert observation.outcome == :succeeded

             assert %{mode: :delta, status: :final, provenance: :provider_reported} =
                      item = observation.measurement

             {item.component, item.unit, item.quantity}
           end) == expected

    assert [attempt] = Enum.uniq(Enum.map(observations, & &1.attempt_id))
    attempt
  end

  defp report(wire, seconds) do
    Wire.deliver_sync(wire, %{
      "type" => "session.usage.updated",
      "usage" => %{"seconds" => seconds}
    })
  end

  defp delegation(wire, id, response) do
    Wire.deliver_sync(wire, %{
      "type" => "session.delegation.created",
      "delegation" => %{"id" => id, "target" => "responses", "response_id" => response}
    })
  end

  defp completion(wire, id, response, input, output) do
    Wire.deliver_sync(wire, %{
      "type" => "response.event",
      "delegation_id" => id,
      "event" => %{
        "type" => "response.completed",
        "response" => %{
          "id" => response,
          "usage" => %{"input_tokens" => input, "output_tokens" => output}
        }
      }
    })
  end

  defp start_controller(model, options) do
    public = [model: model] ++ options
    assert {:ok, config} = GPTLive.new([api_key: "fixture"] ++ public)

    assert {:ok, private} =
             PrivateInit.open(
               [
                 config: config,
                 wire_module: Wire,
                 wire_options: [observer: self()],
                 output_gap_ms: 40
               ],
               5000
             )

    sink = start_supervised!({TestAudioOutputSink, observer: self()})

    policy = %Effective{
      audio_routes: :unrestricted,
      transcript_routes: :unrestricted,
      record_audio: true,
      save_transcripts: true
    }

    tree =
      start_supervised!(
        {SpeechToSpeech.Tree,
         [
           owner: self(),
           agent_id: "agent",
           human_id: "human",
           provider: {GPTLiveSession, public},
           provider_private: private,
           sink: sink,
           frame_identity: %{},
           caller_source: :sts,
           policy: policy,
           usage_context: Observations.context()
         ]}
      )

    capability = SpeechToSpeech.Tree.capability(tree)
    assert_receive {:test_gpt_live_started, wire, _}, 1_000

    assert_receive {:test_gpt_live_control, ^wire,
                    %{"type" => "session.start", "session" => %{"model" => ^model}}},
                   1_000

    Wire.deliver_sync(wire, %{
      "type" => "session.started",
      "session" => %{"id" => "voice-session"}
    })

    assert_receive {:vxpipe_sts_ready, ^capability}, 1_000
    {capability, wire, sink}
  end
end

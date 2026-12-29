defmodule Vxpipe.CallEngine.Capability.GoogleTurnEvidenceTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  import Vxpipe.CallEngine.Speech.GoogleTurns
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech
  alias Vxpipe.CallEngine.Speech.Event
  alias Vxpipe.CallEngine.Speech.TwoWayObservations, as: Observations
  alias Vxpipe.CallEngine.TestAudioOutputSink
  alias Vxpipe.Providers.Google.STS

  for model <- ~w(gemini-3.8-live gemini-4-live gemini-live-1) do
    test "#{model} meters a settled reply once and keeps reported metadata private" do
      model = unquote(model)

      context =
        start_controller("provider",
          model: model,
          response_start?: true,
          usage_context: Observations.context()
        )

      capability = context.capability
      sink = context.sink
      metadata = %{"promptTokenCount" => 37, "responseTokenCount" => 23, "totalTokenCount" => 60}
      message = %{"usageMetadata" => metadata}
      assert {:ok, [{:usage, ^metadata}]} = STS.decode(JSON.encode!(message))
      deliver(context, message)

      assert :sys.get_state(capability).descriptor.usage_identity ==
               %{provider: :google, model: model, provenance: :provider_reported}

      submit_response_input(context, :typed)
      deliver(context, content(%{"outputTranscription" => %{"text" => "HELLO"}}))
      deliver(context, audio_message(1))
      assert_receive {:vxpipe_sts_turn_started, ^capability, "agent", turn, _}, 1_000
      assert_audio(context, 1)
      deliver(context, message)
      deliver(context, content(%{"generationComplete" => true}))
      assert_receive {:test_audio_output_finish, ^sink, credit}, 1_000
      refute_received {:vxpipe_sts_turn_completed, ^capability, _, _, _}
      refute_received {:vxpipe_usage_observations, ^capability, _}
      finish_playback(context, turn, "HELLO", 20)
      Observations.assert_egress(capability, {"google", model}, turn, :succeeded, 20)
      send(capability, {:vxpipe_audio_playback, sink, credit, {:completed, 20}})
      deliver(context, message)
      deliver(context, interaction_end("IDLE"))
      assert [] == SpeechToSpeech.finish_usage(capability)
      refute_received {:vxpipe_usage_observations, ^capability, _}
      refute_received {:vxpipe_sts_turn_completed, ^capability, _, _, _}
    end

    for offsets? <- [true, false] do
      @tag offsets?: offsets?
      test "#{model} interrupts generated output at the playback clock with offsets #{offsets?}",
           tags do
        model = unquote(model)

        context =
          start_controller("provider",
            model: model,
            response_start?: true,
            usage_context: Observations.context()
          )

        capability = context.capability
        sink = context.sink
        submit_response_input(context, :typed)

        for {part, start, stop} <- [{"HELLO", "0s", "0.020s"}, {" THERE", "0.020s", "0.040s"}] do
          words =
            if tags.offsets?,
              do: %{"text" => part, "startOffset" => start, "endOffset" => stop},
              else: %{"text" => part}

          deliver(context, content(%{"outputTranscription" => words}))
        end

        deliver(context, audio_message(1))
        assert_receive {:vxpipe_sts_turn_started, ^capability, "agent", turn, _}, 1_000
        assert_audio(context, 1)
        deliver(context, audio_message(2))
        assert_audio(context, 2)
        finish_generation(context)
        assert :ok = TestAudioOutputSink.playback_progress(sink, 20, 40)
        _caller = start_caller(context)

        assert_receive {:vxpipe_sts_interrupted, ^capability, "agent", ^turn, 20, prefix, _},
                       1_000

        check_prefix(prefix, tags.offsets?)
        Observations.assert_egress(capability, {"google", model}, turn, :cancelled, 20)
        deliver(context, content(%{"interrupted" => true}))
        refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, ^turn, _, _, _}
        refute_received {:vxpipe_usage_observations, ^capability, _}
      end
    end

    test "#{model} cancels the exact outstanding tool once" do
      tool = %{
        "name" => "lookup",
        "description" => "Look up",
        "parametersJsonSchema" => %{"type" => "object"}
      }

      context =
        start_controller("provider", model: unquote(model), response_start?: true, tools: [tool])

      capability = context.capability
      submit_response_input(context, :typed)

      deliver(context, %{
        "toolCall" => %{
          "functionCalls" => [%{"id" => "pending-1", "name" => "lookup", "args" => %{}}]
        }
      })

      assert_receive {:vxpipe_sts_tool_event, ^capability, "agent",
                      %{event: %Event{kind: :tool_call, call_ref: ref}}},
                     1_000

      deliver(context, %{"toolCallCancellation" => %{"ids" => ["other"]}})
      assert %{^ref => %{id: "pending-1"}} = :sys.get_state(context.provider).pending_tools
      refute_received {:vxpipe_sts_tool_event, ^capability, _, _}

      cancel = %{"toolCallCancellation" => %{"ids" => ["pending-1"]}}
      deliver(context, cancel)

      assert_receive {:vxpipe_sts_tool_event, ^capability, "agent",
                      %{event: %Event{kind: :tool_cancelled, call_ref: ^ref}}},
                     1_000

      deliver(context, cancel)

      assert {:error, :stale_request} =
               SpeechToSpeech.send_tool_result(capability, ref, %{"ok" => true})

      refute_received {:vxpipe_sts_tool_event, ^capability, _, _}
    end
  end

  defp check_prefix(prefix, false), do: assert(prefix == :no_prefix)
  defp check_prefix(prefix, true), do: assert({:aligned_prefix, "HELLO", _} = prefix)

  for profile <- [false, true], model <- ~w(gemini-3.8-live gemini-4-live gemini-live-1) do
    test "#{model} transfer hold drains the old response and permits rollback with response-start #{profile}" do
      {context, turn, call} = hold_for_transfer(unquote(profile), unquote(model))
      capability = context.capability
      wire = context.wire
      deliver(context, content(%{"outputTranscription" => %{"text" => "STALE"}}))
      deliver(context, audio_message(2))
      deliver(context, content(%{"generationComplete" => true}))
      deliver(context, interaction_end("IDLE"))
      refute_received {:test_audio_output, _, _}
      refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, ^turn, _, _, _}
      refute_received {:vxpipe_sts_turn_completed, ^capability, _, ^turn, _}
      assert :ok = SpeechToSpeech.send_tool_result(capability, call, %{"value" => "failed"})
      assert_receive {:test_google_sts_control, ^wire, result}, 1_000
      assert JSON.decode!(result)["toolResponse"]
    end
  end
end

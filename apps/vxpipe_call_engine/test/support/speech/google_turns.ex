defmodule Vxpipe.CallEngine.Speech.GoogleTurns do
  @moduledoc "Scripted Google wire and playback interactions at the two-way controller boundary."
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech
  alias Vxpipe.CallEngine.Speech.{Event, PrivateInit, Session}
  alias Vxpipe.CallEngine.{TestAudioOutputSink, TestGoogleSTSTransport}
  alias Vxpipe.Providers.Google.{STS, STSSession}

  def submit_response_input(context, :provider) do
    assert :ok = SpeechToSpeech.push_audio(context.capability, "caller", <<1, 0>>)
    caller = start_caller(context)
    final_caller(context, caller, "CALLER")
    deliver(context, activity("ACTIVITY_END"))
    caller
  end

  def submit_response_input(context, :external) do
    assert :ok = SpeechToSpeech.input_activity(context.capability, :started)
    %{caller: %{turn_ref: caller}} = :sys.get_state(context.provider)
    assert :ok = SpeechToSpeech.input_activity(context.capability, :ended)
    _ = :sys.get_state(context.capability)
    final_caller(context, caller, "EXTERNAL CALLER")
    caller
  end

  def submit_response_input(context, :typed) do
    assert :ok = SpeechToSpeech.push_text(context.capability, "synthetic input")
    %{input_turn: caller} = :sys.get_state(context.provider)
    _ = :sys.get_state(context.capability)
    assert is_reference(caller)
    caller
  end

  def begin_reply(context, :provider) do
    turn = start_caller(context)
    final_caller(context, turn, "CALLER")
    deliver(context, activity("ACTIVITY_END"))
    assert_started(context, turn)
    turn
  end

  def begin_reply(context, mode) do
    if mode == :typed do
      assert :ok = SpeechToSpeech.push_text(context.capability, "synthetic input")
    else
      assert :ok = SpeechToSpeech.input_activity(context.capability, :started)
      assert :ok = SpeechToSpeech.input_activity(context.capability, :ended)
    end

    capability = context.capability
    assert_receive {:vxpipe_sts_turn_started, ^capability, "agent", turn, _}, 1_000
    if mode == :external, do: final_caller(context, turn, "EXTERNAL CALLER")
    turn
  end

  def complete_reply(context, turn, text, index) do
    deliver(context, content(%{"outputTranscription" => %{"text" => text}}))
    deliver(context, audio_message(index))
    assert_audio(context, index)
    finish_generation(context)
    finish_playback(context, turn, text, 20)
    _ = :sys.get_state(context.provider)
  end

  def caller_boundary(context, "external", boundary) do
    assert :ok = SpeechToSpeech.input_activity(context.capability, boundary)
  end

  def caller_boundary(context, "provider", :started) do
    # Real PCM arrives before the provider's VAD onset.
    assert :ok = SpeechToSpeech.push_audio(context.capability, "caller", <<1, 0>>)
    deliver(context, activity("ACTIVITY_START"))
  end

  def caller_boundary(context, "provider", :ended),
    do: deliver(context, activity("ACTIVITY_END"))

  def final_caller(context, turn, text) do
    deliver(context, content(%{"inputTranscription" => %{"text" => text}}))
    capability = context.capability

    assert_receive {:vxpipe_sts_input_event, ^capability,
                    %{
                      event: %Event{
                        kind: :input_transcript,
                        turn_ref: ^turn,
                        text: ^text,
                        final: true
                      }
                    }},
                   1_000
  end

  def assert_settled_without_text(capability, turn) do
    assert_receive {:vxpipe_sts_input_event, ^capability,
                    %{
                      event: %Event{
                        kind: :input_transcript,
                        turn_ref: ^turn,
                        text: "",
                        final: true
                      }
                    }},
                   1_000
  end

  def settle_audio_caller(context) do
    turn = start_caller(context)
    final_caller(context, turn, "CALLER")
    deliver(context, activity("ACTIVITY_END"))
  end

  def assert_new_origin_busy(context, first_context) do
    capability = context.capability
    wire = context.wire
    assert :ok = SpeechToSpeech.release(capability, make_ref())
    assert {:error, :busy} = SpeechToSpeech.push_audio(capability, "caller", <<1, 0>>)
    _ = :sys.get_state(wire)
    refute_received {:test_google_sts_audio, ^wire, <<1, 0>>}
    assert :sys.get_state(context.provider).interaction_context == first_context
  end

  def hold_for_transfer(profile, model \\ "gemini-3.8-live") do
    transfer = %{
      "name" => "transfer",
      "description" => "Transfer the caller",
      "parametersJsonSchema" => %{"type" => "object"}
    }

    context =
      start_controller("provider", model: model, response_start?: profile, tools: [transfer])

    capability = context.capability
    wire = context.wire
    assert :ok = SpeechToSpeech.push_audio(capability, "caller", <<1, 0>>)
    settle_audio_caller(context)
    deliver(context, audio_message(1))
    assert_receive {:vxpipe_sts_turn_started, ^capability, "agent", turn, _}, 1_000
    assert_audio(context, 1)

    deliver(context, %{
      "toolCall" => %{
        "functionCalls" => [%{"id" => "transfer-1", "name" => "transfer", "args" => %{}}]
      }
    })

    assert_receive {:vxpipe_sts_tool_event, ^capability, "agent",
                    %{event: %Event{kind: :tool_call, call_ref: call}}},
                   1_000

    assert :ok = SpeechToSpeech.hold(capability)
    assert_receive {:vxpipe_sts_interrupted, ^capability, "agent", ^turn, 0, :no_prefix, _}
    assert :ok = SpeechToSpeech.release(capability, make_ref())
    refute_received {:test_google_sts_control, ^wire, _cancel}
    {context, turn, call}
  end

  def start_controller(turn_control \\ "provider", provider_options \\ []) do
    sink = start_supervised!({TestAudioOutputSink, observer: self()})

    {usage, provider_options} = Keyword.pop(provider_options, :usage_context)
    {tools, provider_options} = Keyword.pop(provider_options, :tools, [])

    assert {:ok, config} =
             STS.new(
               api_key: "synthetic-google-controller-key",
               model: Keyword.get(provider_options, :model, "gemini-3.8-live"),
               turn_control: turn_control,
               tools: tools
             )

    assert {:ok, private} =
             PrivateInit.open(
               [
                 config: config,
                 wire_module: TestGoogleSTSTransport,
                 wire_options: [observer: self()]
               ],
               5_000
             )

    tree =
      start_supervised!(
        {SpeechToSpeech.Tree,
         owner: self(),
         agent_id: "agent",
         human_id: "caller",
         provider: {STSSession, Keyword.merge([turn_control: turn_control], provider_options)},
         provider_private: private,
         usage_context: usage,
         room_format: %{sample_rate: 48_000, frame_samples: 960, channels: 1},
         sink: sink,
         frame_identity: %{}}
      )

    capability = SpeechToSpeech.Tree.capability(tree)
    assert_receive {:test_google_sts_started, wire, _}, 1_000
    assert_receive {:test_google_sts_control, ^wire, _setup}, 1_000
    TestGoogleSTSTransport.deliver(wire, JSON.encode!(%{"setupComplete" => %{}}))
    assert_receive {:vxpipe_sts_ready, ^capability}, 1_000
    provider = Session.provider(:sys.get_state(capability).session)
    %{capability: capability, provider: provider, sink: sink, wire: wire}
  end

  def start_caller(context) do
    deliver(context, activity("ACTIVITY_START"))
    capability = context.capability
    assert_receive {:vxpipe_sts_speech_started, ^capability, "agent", turn}, 1_000
    turn
  end

  def assert_started(context, turn) do
    capability = context.capability
    assert_receive {:vxpipe_sts_turn_started, ^capability, "agent", ^turn, _}, 1_000
  end

  def deliver(context, message) do
    TestGoogleSTSTransport.deliver_sync(context.wire, JSON.encode!(message))
    _ = :sys.get_state(context.provider)
    _ = :sys.get_state(context.capability)
    _ = :sys.get_state(context.provider)
  end

  def assert_audio(context, index) do
    sink = context.sink
    assert_receive {:test_audio_output, ^sink, frame}, 1_000
    assert frame.sample_rate == 48_000
    assert frame.payload == :binary.copy(<<index::little-signed-16>>, 960)
    assert div(byte_size(frame.payload) * 1_000, frame.sample_rate * 2) == 20
    _ = :sys.get_state(context.capability)
    _ = :sys.get_state(context.provider)
  end

  def finish_generation(context) do
    deliver(context, content(%{"generationComplete" => true}))
    sink = context.sink
    assert_receive {:test_audio_output_finish, ^sink, _}, 1_000
  end

  def finish_playback(context, turn, expected, duration) do
    assert :ok = TestAudioOutputSink.playback_progress(context.sink, duration, duration)
    assert :ok = TestAudioOutputSink.playback_completed(context.sink)
    capability = context.capability

    assert_receive {:vxpipe_sts_agent_transcript, ^capability, "agent", ^expected, ^turn,
                    ^duration, _, _},
                   1_000

    assert_receive {:vxpipe_sts_turn_completed, ^capability, "agent", ^turn, _}, 1_000
    refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, _, _, _, _}
  end

  def activity(type), do: %{"voiceActivity" => %{"type" => type}}
  def content(body), do: %{"serverContent" => body}

  def interaction_end(:missing), do: content(%{"turnComplete" => true})

  def interaction_end(status),
    do: content(%{"turnComplete" => true, "interactionStatus" => status})

  def audio_message(index) do
    content(%{
      "modelTurn" => %{
        "parts" => [
          %{
            "inlineData" => %{
              "mimeType" => "audio/pcm;rate=24000",
              "data" => Base.encode64(:binary.copy(<<index::little-signed-16>>, 480))
            }
          }
        ]
      }
    })
  end
end

defmodule Vxpipe.CallEngine.TestPlayedSpeechRoom do
  @moduledoc "Private compiled speech fixtures with a separately credentialed finite recognizer."
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, ParticipantCapabilitySupervisor}
  alias Vxpipe.CallEngine.{TestAudioOutputSink, TestCallStartup, TestTenantCredentialSource}

  @agent_stt %{
    provider: "google",
    model: "test-buffered",
    credential_name: "output",
    languages: ["en"]
  }
  @tenant "tenant-played-speech"

  def room(mode \\ :provider, media_policy \\ %{}, before_ready \\ fn _, accept -> accept.() end) do
    input = %{
      media_policy: media_policy,
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: %{speech_to_speech: %{provider: "google", model: "test-input-only"}}
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: "Help.",
          first_message: %{mode: "wait_for_input"},
          capabilities: %{speech_to_text: @agent_stt}
        }
      }
    }

    input =
      if mode == :agent do
        put_in(input, [:defaults, :capabilities], %{
          llm: %{provider: "fixture", model: "echo"},
          speech_to_speech: %{provider: "google", model: "test-assisted-input"}
        })
      else
        input
      end

    input =
      if mode == :transfer do
        original = input.participants["assistant"]

        source =
          Map.merge(original, %{
            transfers: ["billing"],
            keypad_actions: %{"caller" => %{"6" => %{type: "transfer", participant: "billing"}}}
          })

        billing =
          Map.merge(original, %{
            prompt: "Billing.",
            transfers: ["assistant"],
            keypad_actions: %{"caller" => %{"7" => %{type: "transfer", participant: "assistant"}}}
          })

        input
        |> Map.put(:wait_sounds, %{call_setup: nil, transfer_to_agent: nil, transfer_joining: nil})
        |> put_in([:participants, "assistant"], source)
        |> put_in([:participants, "billing"], billing)
      else
        input
      end

    assert {:ok, flow} = Flow.new(input, resource_id: "flow", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: @tenant,
               actor_id: "actor"
             )

    assert {:ok, plan} =
             FlowCompiler.compile(flow, invocation, %{host_tools: %{}},
               transcript_policy: :agent_output
             )

    agent = plan.participants["assistant"]
    sink = start_supervised!({TestAudioOutputSink, observer: self()})

    credentials = %{
      {@tenant, "google", "default"} => %{"api_key" => "guest-key"},
      {@tenant, "google", "output"} => %{"api_key" => "test-transcription"}
    }

    assert {:ok, opened} =
             TestCallStartup.start_call(plan,
               archive: [
                 enabled: true,
                 writer: {CallEngine.TestCollectingArchiveWriter, self()},
                 maximum_pending_facts: 128,
                 retry_delay_ms: 5,
                 drain_timeout_ms: 1_000
               ],
               credential_source: {TestTenantCredentialSource, {:await, self(), credentials}}
             )

    [{authority, _}] = Registry.lookup(CallEngine.RoomRegistry, {plan.tenant_id, plan.room_id})
    track = %{track_id: "microphone", codec: :linear16, sample_rate: 16_000, channels: 1}

    assert {:ok, command} =
             CallEngine.Command.AttachConnection.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               incarnation_id: opened.incarnation_id,
               participant_id: plan.participants["caller"].participant_id,
               connection_id: "test-#{System.unique_integer([:positive])}",
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    assert {:ok, attachment} =
             CallEngine.TestTransferConnection.attach(command, sink, input_track: track)

    assert_receive {:tenant_credential_resolver_waiting, resolver}, 2_000
    send(resolver, :resolve)
    TestCallStartup.install_sts_fixture(authority, wire_options: [observer: self()])
    assert_receive {:alternate_setup, provider, wire, _}, 2_000

    capability =
      ParticipantCapabilitySupervisor.whereis_speech_to_speech(
        plan.tenant_id,
        plan.room_id,
        agent.participant_id
      )

    before_ready.(capability, fn -> send(provider, {:accepted, wire}) end)
    TestCallStartup.await_ready(plan.room_id, sink)
    TestCallStartup.await_open(plan)

    %{
      plan: plan,
      authority: authority,
      provider: provider,
      capability: capability,
      sink: sink,
      agent: agent,
      command: command,
      attachment: attachment,
      opened: opened
    }
  end
end

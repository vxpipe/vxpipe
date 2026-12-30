defmodule Vxpipe.CallEngine.TestMorseTransferRoom do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler}
  alias Vxpipe.CallEngine.Command.AttachConnection
  alias Vxpipe.CallEngine.ParticipantCapabilitySupervisor
  alias Vxpipe.CallEngine.TestAudioOutputSink
  alias Vxpipe.CallEngine.TestCallStartup
  alias Vxpipe.CallEngine.TestTransferConnection
  alias Vxpipe.CallEngine.Speech.Session
  alias Vxpipe.Providers.MorseCode.DuplexSTSSession
  @tenant "tenant-sts-transfer"

  def morse_room(destination_capabilities, options \\ []) do
    configure_provider()

    speech =
      case Keyword.get(options, :turn_control) do
        nil -> %{provider: "morse_code", model: "morse-duplex", options: %{}}
        mode -> %{provider: "morse_code", model: "morse", options: %{turn_control: mode}}
      end

    caller_models =
      if Keyword.get(options, :caller_stt?, false) or
           not Map.has_key?(destination_capabilities, :speech_to_speech),
         do: %{speech_to_text: %{provider: "morse_code", model: "morse"}},
         else: %{}

    source = %{
      schema_version: Flow.schema_version(),
      wait_sounds: %{call_setup: nil},
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{model_type: "speech_to_speech", capabilities: caller_models},
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: "Answer the caller.",
          tools: %{},
          keypad_actions: %{"caller" => %{"6" => %{type: "transfer", participant: "billing"}}},
          transfers: ["billing"],
          first_message: %{mode: "wait_for_input"},
          capabilities: %{speech_to_speech: speech}
        },
        "billing" => %{
          type: "agent",
          prompt: "Handle billing.",
          tools: %{},
          transfers: [],
          first_message: Keyword.get(options, :first_message, %{mode: "wait_for_input"}),
          while_present: Keyword.get(options, :destination_policy, %{}),
          model_type:
            if(Map.has_key?(destination_capabilities, :speech_to_speech),
              do: "speech_to_speech",
              else: "llm"
            ),
          capabilities: destination_capabilities
        }
      }
    }

    source =
      if Keyword.get(options, :privacy_participant?, false) do
        put_in(source, [:participants, "privacy"], %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"},
          capabilities: %{},
          while_present: Keyword.get(options, :privacy_policy, %{record_audio: false})
        })
      else
        source
      end

    source =
      if Keyword.get(options, :onward?, false) do
        models = Keyword.get(options, :onward_models, destination_capabilities)
        type = if Map.has_key?(models, :speech_to_speech), do: "speech_to_speech", else: "llm"

        next = %{
          source.participants["billing"]
          | while_present: %{record_audio: false},
            capabilities: models,
            model_type: type
        }

        next =
          if Keyword.get(options, :rollback?, false),
            do: put_in(next, [:capabilities, :llm, :model], "test:unavailable"),
            else: next

        source
        |> put_in([:participants, "billing", :transfers], ["support"])
        |> put_in([:participants, "support"], next)
      else
        source
      end

    source = Map.put(source, :media_policy, Keyword.get(options, :media_policy, %{}))
    assert {:ok, spec} = Flow.new(source, resource_id: "sts-transfer", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(
               %{flow: %{id: "sts-transfer", revision: 1}, transport: %{type: "web"}},
               tenant_id: @tenant,
               actor_id: "actor-sts-transfer"
             )

    assert {:ok, plan} =
             FlowCompiler.compile(
               spec,
               invocation,
               %{host_tools: %{}},
               Keyword.take(options, [:transcript_policy])
             )

    caller = Map.fetch!(plan.participants, "caller")
    agent = Map.fetch!(plan.participants, "assistant")
    destination = Map.fetch!(plan.participants, "billing")
    sink = start_supervised!({TestAudioOutputSink, observer: self()})

    assert {:ok, opened} =
             TestCallStartup.start_call(plan, Keyword.take(options, [:credential_source]))

    assert {:ok, command} =
             AttachConnection.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               incarnation_id: opened.incarnation_id,
               participant_id: caller.participant_id,
               connection_id: "source-#{System.unique_integer([:positive])}",
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    track = %{
      track_id: "microphone",
      codec: :linear16,
      sample_rate: 16_000,
      channels: 1
    }

    assert {:ok, _attachment} =
             TestTransferConnection.attach(
               command,
               sink,
               [input_track: track] ++ Keyword.take(options, [:source_control?])
             )

    TestCallStartup.await_ready(plan.room_id)

    [{authority, _}] = Registry.lookup(CallEngine.RoomRegistry, {plan.tenant_id, plan.room_id})

    capability =
      ParticipantCapabilitySupervisor.whereis_speech_to_speech(
        plan.tenant_id,
        plan.room_id,
        agent.participant_id
      )

    assert is_pid(capability)

    %{
      plan: plan,
      opened: opened,
      command: command,
      authority: authority,
      caller: caller,
      agent: agent,
      destination: destination,
      capability: capability,
      provider: Session.provider(:sys.get_state(capability).session)
    }
  end

  # Hold the outbound tool receipt without delaying handoff signaling.
  def with_delayed_tool_receipt(source, fun) do
    bridge = CallEngine.Capability.SpeechToSpeech.Tree.tool_completions(source)
    :ok = :sys.suspend(bridge)

    try do
      fun.()
    after
      :sys.resume(bridge)
    end
  end

  defp configure_provider do
    settings = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)

    speech = [
      providers: %{
        DuplexSTSSession => [enabled: true],
        Vxpipe.Providers.MorseCode.STSSession => [enabled: true]
      }
    ]

    Application.put_env(
      :vxpipe_call_engine,
      CallEngine.Application,
      Keyword.put(settings, :speech_to_speech, speech)
    )
  end
end

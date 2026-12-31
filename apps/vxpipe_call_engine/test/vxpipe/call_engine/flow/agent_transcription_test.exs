defmodule Vxpipe.CallEngine.Flow.AgentTranscriptionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, PlanStartup}
  alias Vxpipe.CallEngine.Flow.CapabilityRequirements
  alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources
  alias Vxpipe.CallEngine.TestTenantCredentialSource

  @morse %{provider: "morse_code", model: "morse"}
  @flux %{
    provider: "deepgram",
    model: "flux-general-en",
    credential_name: "unused",
    options: %{encoding: "linear16", sample_rate: 48_000}
  }
  @agent_path ["participants", "agent", "capabilities", "speech_to_text"]

  test "an agent cannot borrow the call-wide recognizer for audio it plays" do
    for model <- ["test-input-only", "test-audio-only"] do
      source = update_in(source(model), [:participants, "agent"], &Map.delete(&1, :capabilities))
      assert {:ok, flow} = parse(source)

      assert agent_recognition(flow, "agent") == []
      assert {:ok, plan} = compile(flow, :selected)
      assert plan.transcript_sources.outputs == %{"agent" => :none}
      assert TranscriptSources.valid?(plan)
      assert {:ok, startup} = PlanStartup.new(plan, options())
      refute startup.speech_to_speech.agent_transcription
      refute plan.participants["agent"].capabilities.speech_to_text
      assert {:error, _} = compile(flow, :legacy)
    end
  end

  test "explicit inheritance resolves the call binding without the caller's VAD" do
    input =
      source("test-audio-only")
      |> put_in([:participants, "agent"], %{
        type: "agent",
        prompt: "Help.",
        inherit_speech_to_text: true
      })
      |> put_in([:defaults, :capabilities, :speech_to_text], Map.put(@morse, :vad, true))

    assert {:ok, flow} = parse(input)
    assert [%{selection: %{model: "morse", vad: false}}] = agent_recognition(flow, "agent")
    assert {:ok, plan} = compile(flow, :selected)
    assert plan.transcript_sources.outputs == %{"agent" => :agent_stt}
    assert plan.participants["caller"].capabilities.speech_to_text.vad
    refute plan.participants["agent"].capabilities.speech_to_text.vad
    assert TranscriptSources.valid?(plan)

    assert {:error, _} =
             parse(
               put_in(input, [:participants, "agent", :capabilities], %{speech_to_text: @morse})
             )

    assert {:ok, missing} =
             parse(update_in(input, [:defaults, :capabilities], &Map.delete(&1, :speech_to_text)))

    assert {:error, _} = compile(missing, :selected)
  end

  test "one recognizer selected by both roles has separate uses and no agent microphone" do
    assert {:ok, flow} = parse(source("test-audio-only"))

    uses = Enum.filter(CapabilityRequirements.consumers(flow), &(&1.kind == :speech_to_text))

    assert [
             %{
               owner: "agent",
               purpose: :agent_transcription,
               status: :required,
               path: @agent_path
             },
             %{owner: "caller", purpose: :caller_recognition, status: :required}
           ] = uses

    assert {:error, %{code: :unsupported_call_plan}} = compile(flow, :legacy)
    assert {:ok, plan} = compile(flow, :selected)
    assert plan.transcript_policy == :selected
    assert %{caller: :human_stt, outputs: %{"agent" => :agent_stt}} = plan.transcript_sources
    assert TranscriptSources.valid?(plan)
    agent = plan.participants["agent"]
    caller = plan.participants["caller"]
    assert agent.capabilities.speech_to_text.model == "morse"
    assert caller.capabilities.speech_to_text.model == "morse"
    assert {:ok, startup} = PlanStartup.new(plan, options())
    refute Map.get(startup.speech_to_text_runtimes, agent.participant_id)
    assert Map.get(startup.speech_to_text_runtimes, caller.participant_id)
    assert startup.speech_to_speech.agent_transcription
    assert {:error, _} = PlanStartup.new(plan, [])
  end

  test "native caller text can coexist with recognition of played agent speech" do
    input =
      update_in(
        source("test-input-only"),
        [:defaults, :capabilities],
        &Map.delete(&1, :speech_to_text)
      )

    assert {:ok, flow} = parse(input)
    assert {:ok, plan} = compile(flow, :selected)
    assert %{caller: :sts, outputs: %{"agent" => :agent_stt}} = plan.transcript_sources
    assert {:ok, startup} = PlanStartup.new(plan, options())
    refute Enum.any?(Map.values(startup.speech_to_text_runtimes))
    assert startup.speech_to_speech.agent_transcription
  end

  test "changing the agent binding or its pinned transcript source invalidates the plan" do
    assert {:ok, flow} = parse(source("test-audio-only"))
    assert {:ok, plan} = compile(flow, :selected)
    agent = plan.participants["agent"]
    selection = agent.capabilities.speech_to_text

    for changed <- [
          put_in(plan.participants["agent"].capabilities.speech_to_text, nil),
          put_in(plan.participants["agent"].capabilities.speech_to_text, %{selection | vad: true}),
          put_in(plan.transcript_sources.outputs["agent"], :sts)
        ] do
      refute TranscriptSources.valid?(changed)
      assert {:error, _} = PlanStartup.validate(changed, options())
      assert {:error, _} = PlanStartup.new(changed, options())
    end
  end

  test "a transferred agent uses its own binding while a native agent's selection stays dormant" do
    draft = source("test-audio-only")

    input =
      draft
      |> put_in([:participants, "other"], draft.participants["agent"])
      |> put_in([:participants, "agent", :transfers], ["other"])
      |> put_in([:participants, "agent", :capabilities, :speech_to_speech], @morse)

    assert {:ok, flow} = parse(input)
    assert flow.participants["agent"].capabilities.speech_to_text.model == "morse"
    assert [] = agent_recognition(flow, "agent")

    assert [%{owner: "other", path: ["participants", "other", "capabilities", "speech_to_text"]}] =
             agent_recognition(flow, "other")

    assert {:ok, plan} = compile(flow, :selected)
    assert %{"agent" => :sts, "other" => :agent_stt} = plan.transcript_sources.outputs
    assert is_nil(plan.participants["agent"].capabilities.speech_to_text)
    assert {:ok, startup} = PlanStartup.new(plan, options())
    refute startup.speech_to_speech.agent_transcription

    assert {:ok, other} =
             PlanStartup.agent_destination(plan, plan.participants["other"], options())

    assert other.speech_to_speech.agent_transcription

    wrong =
      put_in(
        plan.participants["agent"].capabilities.speech_to_text,
        plan.participants["other"].capabilities.speech_to_text
      )

    refute TranscriptSources.valid?(wrong)
    assert {:error, _} = PlanStartup.validate(wrong, options())
  end

  test "an active agent cannot use a conversational recognizer with no finalization" do
    input =
      put_in(
        source("test-input-only"),
        [:participants, "agent", :capabilities, :speech_to_text],
        @flux
      )

    assert {:ok, flow} = parse(input)

    assert {:error,
            %{code: :unsupported_call_plan, details: %{"path" => @agent_path, "reason" => reason}}} =
             compile(flow, :selected)

    assert reason =~ "compatible speech-to-text"
  end

  test "a transfer target and initial agent must agree with the room rate and the pinned purpose" do
    assert {:ok, flow} = parse(source("test-input-only"))
    assert {:ok, plan} = compile(flow, :selected)
    agent = plan.participants["agent"]

    wrong =
      Keyword.put(options(), :room_format, %{sample_rate: 48_000, frame_samples: 960, channels: 1})

    assert {:error, _} = PlanStartup.validate(plan, wrong)
    assert {:error, _} = PlanStartup.new(plan, wrong)
    assert {:error, _} = PlanStartup.agent_destination(plan, agent, wrong)
    changed = put_in(agent.capabilities.speech_to_text, nil)
    assert {:error, _} = PlanStartup.agent_destination(plan, changed, options())
    legacy = %{plan | transcript_policy: nil, transcript_sources: nil}
    assert {:error, _} = PlanStartup.validate(legacy, options())
    assert {:error, _} = PlanStartup.new(legacy, options())
  end

  test "a matching 48 kHz agent can activate in a 48 kHz room" do
    input =
      put_in(
        source("test-input-only"),
        [:participants, "agent", :capabilities, :speech_to_text],
        Map.put(@morse, :options, %{sample_rate: 48_000})
      )

    assert {:ok, flow} = parse(input)
    assert {:ok, plan} = compile(flow, :selected)

    opts =
      Keyword.put(options(), :room_format, %{sample_rate: 48_000, frame_samples: 960, channels: 1})

    assert :ok = PlanStartup.validate(plan, opts)
    assert {:ok, startup} = PlanStartup.new(plan, opts)

    assert startup.speech_to_speech.agent_transcription.binding.descriptor.format.sample_rate ==
             48_000
  end

  test "an audio-only agent cannot verify a fixed spoken opening before it plays" do
    assert {:ok, flow} = parse(source("test-audio-only"))
    assert {:ok, plan} = compile(flow, :selected)
    agent = %{plan.participants["agent"] | first_message: :fixed, first_message_text: "HELLO"}
    changed = put_in(plan.participants["agent"], agent)
    assert {:error, _} = PlanStartup.validate(changed, options())
    assert {:error, _} = PlanStartup.new(changed, options())
    assert {:error, _} = PlanStartup.agent_destination(changed, agent, options())
  end

  test "removing both the pins and the agent binding cannot revive a legacy output gap" do
    assert {:ok, flow} = parse(source("test-input-only"))
    assert {:ok, plan} = compile(flow, :selected)
    legacy = %{plan | transcript_policy: nil, transcript_sources: nil}
    legacy = put_in(legacy.participants["agent"].capabilities.speech_to_text, nil)
    refute TranscriptSources.valid?(legacy)
    assert {:error, _} = PlanStartup.validate(legacy, options())
    assert {:error, _} = PlanStartup.new(legacy, options())
  end

  test "a malformed legacy agent cannot bypass output source validation" do
    assert {:ok, flow} = parse(source("test-input-only"))
    assert {:ok, plan} = compile(flow, :selected)
    legacy = %{plan | transcript_policy: nil, transcript_sources: nil}
    refute TranscriptSources.valid?(put_in(legacy.participants["agent"].capabilities, nil))
  end

  test "an authored fixed greeting fails before private compilation can admit it" do
    input =
      put_in(source("test-input-only"), [:participants, "agent", :first_message], %{
        mode: "fixed",
        text: "HELLO"
      })

    assert {:ok, flow} = parse(input)

    assert {:error,
            %{
              code: :unsupported_call_plan,
              details: %{"path" => ["participants", "agent", "first_message", "mode"]}
            }} =
             compile(flow, :selected)
  end

  test "an incompatible future transfer destination fails preflight on an initially native call" do
    input =
      transfer_source(%{provider: "morse_code", model: "morse", options: %{sample_rate: 8_000}})

    assert {:ok, flow} = parse(input)
    assert {:ok, plan} = compile(flow, :selected)
    assert {:error, _} = PlanStartup.validate(plan, options())
    assert {:error, _} = PlanStartup.new(plan, options())

    assert {:error, _} =
             PlanStartup.agent_destination(plan, plan.participants["other"], options())
  end

  test "a transferred agent uses its own credential, language and usage identity for the finite job" do
    choice = %{
      provider: "google",
      model: "test-buffered",
      languages: ["en"],
      credential_name: "output"
    }

    assert {:error, _} = Vxpipe.CallEngine.Speech.Offerings.resolve(:stt, "google", choice.model)
    assert {:ok, flow} = parse(transfer_source(choice))
    assert {:ok, plan} = compile(flow, :selected)
    other = plan.participants["other"]
    assert other.capabilities.speech_to_text.credential_name == "output"

    assert {:error,
            %{details: %{"path" => ["participants", "other", "capabilities", "speech_to_text"]}}} =
             PlanStartup.agent_destination(plan, other, options())

    credentials = %{
      {"tenant", "google", "default"} => %{"api_key" => "guest-key"},
      {"tenant", "google", "output"} => %{"api_key" => "test-transcription"}
    }

    opts = [credential_source: {TestTenantCredentialSource, {self(), credentials}}]
    assert {:ok, destination} = PlanStartup.agent_destination(plan, other, opts)
    recognition = destination.speech_to_speech.agent_transcription
    assert recognition.usage_provider.model == choice.model

    assert recognition.usage_provider.integration_id ==
             Vxpipe.CallEngine.Flow.CapabilitySelection.identity(
               other.capabilities.speech_to_text,
               "tenant"
             )

    assert recognition.binding.descriptor.usage_identity.model == choice.model
    {_, public} = recognition.binding.provider
    assert Keyword.get(public, :languages) == ["en"]
    refute inspect(destination.speech_to_speech) =~ "test-transcription"
  end

  defp transfer_source(recognizer) do
    initial = source("test-input-only")
    target = put_in(initial.participants["agent"].capabilities.speech_to_text, recognizer)

    initial
    |> put_in([:participants, "other"], target.participants["agent"])
    |> put_in([:participants, "agent", :transfers], ["other"])
    |> put_in([:participants, "agent", :capabilities, :speech_to_speech], @morse)
  end

  test "an inactive agent selection does not require credentials or activate a microphone" do
    input =
      source("test-input-only")
      |> put_in([:defaults, :capabilities, :speech_to_speech], @morse)
      |> put_in([:participants, "agent", :capabilities, :speech_to_text], @flux)

    assert {:ok, flow} = parse(input)
    assert flow.participants["agent"].capabilities.speech_to_text.credential_name == "unused"
    assert [] = agent_recognition(flow, "agent")
    assert [] = CapabilityRequirements.credentials(flow)

    for policy <- [:legacy, :selected] do
      assert {:ok, plan} = compile(flow, policy)
      assert is_nil(plan.participants["agent"].capabilities.speech_to_text)
      assert {:ok, _} = PlanStartup.new(plan, [])
    end
  end

  defp agent_recognition(flow, owner) do
    Enum.filter(CapabilityRequirements.consumers(flow), fn use ->
      use.owner == owner and use.purpose == :agent_transcription
    end)
  end

  defp source(model) do
    %{
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "agent"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: %{
          speech_to_text: @morse,
          speech_to_speech: %{provider: "google", model: model}
        }
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "agent" => %{type: "agent", prompt: "Help.", capabilities: %{speech_to_text: @morse}}
      }
    }
  end

  defp parse(input), do: Flow.new(input, resource_id: "flow", revision: 1)

  defp options do
    credentials = %{{"tenant", "google", "default"} => %{"api_key" => "guest-key"}}
    [credential_source: {TestTenantCredentialSource, {self(), credentials}}]
  end

  defp compile(flow, policy) do
    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor"
             )

    FlowCompiler.compile(flow, invocation, %{host_tools: %{}}, transcript_policy: policy)
  end
end

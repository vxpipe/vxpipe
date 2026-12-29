defmodule Vxpipe.Providers.Deepgram.FluxCompatibilityTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{
    CallInvocation,
    CapabilityCatalog,
    Flow,
    FlowCompiler,
    SpeechToTextRuntime
  }

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TestTurnCall}
  alias Vxpipe.Providers.Deepgram.{Flux, STTSession}

  @tenant "tenant-demo"
  @english "flux-general-en"
  @multi "flux-general-multi"
  @media %{encoding: "linear16", sample_rate: 16_000}

  # Reference integration IDs from released Flow inputs on cc57b4353.
  for {model, languages, preferences, pinned, wire, hints, id} <- [
        {"flux", nil, nil, "flux", @multi, [],
         "13dbee465f9646f919c278a64c1b1bf052fe212347453357a79b8d98ff384670"},
        {"flux", ["en"], nil, "flux", @english, [],
         "4c1b87e94efea642de8f888be36ddfd9fbb6c16cce41f161c20d40c1efddf181"},
        {"flux", ["en"], [], @multi, @multi, [],
         "210ba86ffea16b77dd44f1eb6e2de7b73fd0d5b564d54d2e51bd1443117c7b04"},
        {"flux", ["en"], ["en"], @multi, @multi, ["en"],
         "b025dccf6c1aab1221bc046f5380576c9a35d6335e4c8f9e4ec77130f6cc7ec2"},
        {@english, nil, ["es", "en"], @english, @english, [],
         "eefc089676d1e36452a3e0d80dd64171bd2c53df55e0adbfc8c6685742754dd8"},
        {@multi, nil, ["es", "en"], @multi, @multi, ["es", "en"],
         "05898c50184cb24d47b0a480ba27918303bb2cabdd7d3934beefc4b3bab35bd5"}
      ] do
    test "#{model} with languages #{inspect(languages)} and call preferences #{inspect(preferences)}" do
      selection = compile_selection(unquote(model), unquote(languages), unquote(preferences))
      assert selection.model == unquote(pinned)
      assert CapabilitySelection.identity(selection, @tenant) == unquote(id)
      assert %{vad: false, credential_name: "default"} = selection

      bindings = %{{@tenant, "deepgram", "default"} => %{"api_key" => "offline-fixture"}}
      source = {TestTenantCredentialSource, {self(), bindings}}

      assert {:ok, {STTSession, config}, _settings} =
               SpeechProviderResolution.resolve_provider(
                 selection,
                 @tenant,
                 [credential_source: source],
                 :speech_to_text
               )

      assert {:ok, options} = CapabilityCatalog.speech_options(selection)
      assert {:ok, descriptor} = STTSession.configure(options)
      assert descriptor.usage_identity.provider == :deepgram
      assert descriptor.usage_identity.model == unquote(wire)
      identity = SpeechToTextRuntime.usage_identity(STTSession, config)
      assert {:ok, usage} = SpeechProviderResolution.usage_provider(@tenant, selection, identity)
      assert usage.name == "deepgram"
      assert usage.model == unquote(wire)
      assert usage.integration_id == unquote(id)

      request = URI.parse(Flux.connection_options(config).url)

      assert {request.scheme, request.host, request.path} ==
               {"wss", "api.deepgram.com", "/v2/listen"}

      assert Enum.to_list(URI.query_decoder(request.query)) ==
               [{"encoding", "linear16"}, {"model", unquote(wire)}, {"sample_rate", "16000"}] ++
                 Enum.map(unquote(hints), &{"language_hint", &1})
    end
  end

  test "catalog recommendation, low-level default and synthesis voice stay independent" do
    assert [%{id: @english, default: false}, %{id: @multi, default: true}] = STTSession.models()

    assert {:ok, %Flux{model: @english}} =
             Flux.new(api_key: "fixture", encoding: :linear16, sample_rate: 16_000)

    input = %{provider: "deepgram", model: "flux", options: %{voice: "hannah"}}
    assert {:ok, voice} = CapabilitySelection.new(input, :text_to_speech, [])
    assert {:ok, options} = CapabilityCatalog.speech_options(voice)
    assert Keyword.fetch!(options, :model) == "flux-hannah-en"
  end

  defp compile_selection(model, languages, preferences) do
    input = %{provider: "deepgram", model: model, options: @media}
    input = if languages, do: Map.put(input, :languages, languages), else: input
    source = TestTurnCall.flow(speech_to_text: input)

    source =
      if preferences, do: Map.put(source, :conversation_languages, preferences), else: source

    assert {:ok, flow} = Flow.new(source, resource_id: "example", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "example", revision: 1}, transport: %{type: "web"}},
               tenant_id: @tenant,
               actor_id: "actor-demo"
             )

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
    Map.fetch!(plan.participants, "caller").capabilities.speech_to_text
  end
end

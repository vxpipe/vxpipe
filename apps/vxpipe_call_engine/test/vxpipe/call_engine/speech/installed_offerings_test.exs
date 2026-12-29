defmodule Vxpipe.CallEngine.Speech.InstalledOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CapabilityCatalog, ModelCatalog, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.{SpeechToSpeechRuntime, SpeechToTextRuntime, TextToSpeechRuntime}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.{SpeechProviderResolution, SpeechToSpeechActivation}
  alias Vxpipe.CallEngine.{CutoffModels, SpeechWireIdentity}
  alias Vxpipe.CallEngine.Speech.ConversationLanguages
  alias Vxpipe.Providers.Registry

  # Independent saved selections and observable contracts captured at 4519970fc.
  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @inventory @external_resource |> File.read!() |> JSON.decode!()
  @kinds %{"stt" => :speech_to_text, "tts" => :text_to_speech, "sts" => :speech_to_speech}
  @tenant "speech-baseline"
  # Per-key results for this same preference list captured on 6983e1315.
  @preferences ~w(cmn-Hans-CN zh fr en es)

  test "the fixed registry and authoring catalog have exactly the captured models in order" do
    installed =
      for {provider, capabilities} <- Enum.sort(Registry.catalog()),
          capability <- Enum.sort(capabilities),
          capability in [:stt, :tts, :sts],
          model <- listed_models(provider, capability) do
        {provider, to_string(capability), model.id, model.name, model.default, defaults(model),
         Map.get(model, :requires_llm, false)}
      end

    expected =
      for item <- @inventory do
        {item["provider"], item["capability"], item["model"], item["name"], item["default"],
         item["options"], item["requires_llm"]}
      end

    assert installed == expected
  end

  test "every playable model has exactly one cutoff profile, including unsupported cases" do
    actual =
      for {provider, kind, _profile, models} <- CutoffModels.profiles(),
          id <- models,
          do: {provider, to_string(kind), id}

    expected =
      for item <- @inventory,
          item["capability"] != "stt",
          do: {item["provider"], item["capability"], item["model"]}

    assert Enum.sort(actual) == Enum.sort(expected)
  end

  for {{provider, capability}, [_, _ | _] = siblings} <-
        Enum.group_by(@inventory, &{&1["provider"], &1["capability"]}) do
    for item <- siblings do
      test "#{provider} #{capability} #{item["model"]} rejects an explicit unsupported locale at the language field" do
        input = unquote(Macro.escape(Map.take(item, ~w(provider model options))))
        kind = Map.fetch!(@kinds, unquote(capability))
        explicit = Map.put(input, "languages", ["cmn-Hans-CN"])

        assert {:error, %{code: :invalid_flow, details: %{"path" => ["selection", "languages"]}}} =
                 CapabilitySelection.new(explicit, kind, ["selection"])
      end
    end

    test "#{provider} #{capability} keeps the selected sibling and preferences in either order and concurrently" do
      assert {:ok, @preferences} = ConversationLanguages.validate(@preferences)
      siblings = unquote(Macro.escape(siblings))

      for order <- [siblings, Enum.reverse(siblings)] do
        expected = Enum.map(order, & &1["usage"])
        assert Enum.map(order, &prepare_sibling/1) == expected

        concurrent =
          order
          |> Task.async_stream(&prepare_sibling/1, max_concurrency: 4, timeout: 5_000)
          |> Enum.map(fn {:ok, identity} -> identity end)

        assert concurrent == expected
      end
    end
  end

  defp prepare_sibling(item) do
    input = Map.take(item, ~w(provider model options))
    kind = Map.fetch!(@kinds, item["capability"])
    hints = resolve_hints(item)

    assert {:ok, selection} =
             CapabilitySelection.new(Map.put(input, "languages", hints), kind, ["selection"])

    assert {:ok, {session, options}, private} = prepare(selection, item["requires_llm"])
    assert inspect(session) == item["session"]
    assert_request(item, private)
    assert {:ok, descriptor} = session.configure(options)
    json(descriptor.usage_identity)
  end

  defp resolve_hints(item) do
    kind = String.to_existing_atom(item["capability"])
    hints = ConversationLanguages.resolve(@preferences, kind, item["provider"], item["model"])
    assert hints == Map.fetch!(item, "hints")
    hints
  end

  for item <- @inventory do
    test "#{item["provider"]} #{item["capability"]} #{item["model"]} retains its saved identity and runtime" do
      item = unquote(Macro.escape(item))
      resolve_hints(item)
      kind = Map.fetch!(@kinds, item["capability"])
      input = Map.take(item, ~w(provider model options))
      assert {:ok, selection} = CapabilitySelection.new(input, kind, ["selection"])
      assert CapabilitySelection.identity(selection, @tenant) == item["integration_id"]
      assert {:ok, session} = CapabilityCatalog.adapter(selection)
      assert inspect(session) == item["session"]
      assert {:ok, public} = CapabilityCatalog.speech_options(selection)
      assert {:ok, descriptor} = session.configure(public)
      assert_contract(descriptor, item)
      assert_omitted_model(selection, public, item)

      assert {:ok, {^session, options}, private} = prepare(selection, item["requires_llm"])
      assert {:ok, configured} = session.configure(options)
      assert_contract(configured, item)
      assert_request(item, private)
    end
  end

  defp assert_request(%{"provider" => "morse_code"}, private) do
    refute Keyword.has_key?(private, :config)
    refute Keyword.has_key?(private, :wire_module)
    refute Keyword.has_key?(private, :request_module)
  end

  defp assert_request(item, private) do
    expected =
      case {item["provider"], item["capability"], item["model"]} do
        {"fish_audio", "sts", "live-3"} -> "/v1/duplex/converse"
        {"google", "sts", "gemini-live-duplex-1"} -> "gemini-live-duplex-1"
        {"google", kind, id} when kind in ["stt", "sts"] -> "models/" <> id
        {"deepgram", "tts", "flux"} -> "flux-hannah-en"
        {_, _, id} -> id
      end

    assert SpeechWireIdentity.request(Keyword.fetch!(private, :config)) == expected
  end

  defp listed_models(provider, capability) do
    assert {:ok, adapter} = Registry.resolve_capability(provider, capability)
    kind = Map.fetch!(@kinds, to_string(capability))
    assert {:ok, models} = ModelCatalog.models(provider, to_string(kind))
    assert Enum.map(models, & &1.id) == Enum.map(adapter.models(), & &1.id)
    models
  end

  defp defaults(%{voices: nil} = model), do: Map.get(model, :options, %{})

  defp defaults(%{voices: voices} = model) do
    voice =
      case voices do
        %{type: :free_text, default: id} -> id
        %{type: :list, values: values} -> Enum.find(values, & &1.default).id
      end

    Map.put(Map.get(model, :options, %{}), voices.parameter, voice)
  end

  defp assert_omitted_model(selection, public, item) do
    capability = String.to_existing_atom(item["capability"])
    assert {:ok, catalog} = Registry.resolve_capability(selection.provider, capability)
    assert {:ok, descriptor} = catalog.configure(Keyword.delete(public, :model))
    assert to_string(descriptor.usage_identity.model) == item["omitted"]
  end

  defp assert_contract(descriptor, item) do
    assert to_string(descriptor.kind) == item["capability"]
    assert to_string(descriptor.readiness) == item["readiness"]
    assert to_string(descriptor.endpointing) == item["endpointing"]
    assert descriptor.format.sample_rate == item["sample_rate"]
    assert descriptor.turn_control_supported == item["turn_control"]
    assert json(descriptor.usage_identity) == item["usage"]
    assert json(descriptor.settings) == item["settings"]
  end

  defp json(%_{} = config), do: json(Map.from_struct(config))
  defp json(map), do: map |> JSON.encode!() |> JSON.decode!()

  defp prepare(selection, requires_llm) do
    opts = credentials(selection.provider)

    assert {:ok, selected, settings} =
             SpeechProviderResolution.resolve_provider(selection, @tenant, opts, selection.kind)

    case selection.kind do
      :speech_to_text ->
        SpeechToTextRuntime.provider(selected, settings)

      :text_to_speech ->
        assert {:ok, provider, private, _} = TextToSpeechRuntime.provider(selected, settings)
        {:ok, provider, private}

      :speech_to_speech ->
        activation =
          if requires_llm,
            do: :speech_with_llm,
            else: %SpeechToSpeechActivation{system_prompt: "", tools: []}

        SpeechToSpeechRuntime.provider(selected, settings, activation)
    end
  end

  defp credentials("morse_code"), do: []

  defp credentials(provider) do
    bindings = %{{@tenant, provider, "default"} => payload(provider)}
    [credential_source: {TestTenantCredentialSource, {self(), bindings}}]
  end

  defp payload("morse_code_api"), do: %{"base_url" => "https://morsecode.vxpipe.com"}
  defp payload("soniox"), do: %{"api_key" => "offline", "region" => "us"}
  defp payload(_), do: %{"api_key" => "offline"}
end

defmodule Vxpipe.CallEngine.Speech.RecognitionLookupTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CapabilityCatalog, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Offerings, RecognitionFixture}
  alias Vxpipe.Providers.Deepgram.STTSession
  alias Vxpipe.Providers.Registry

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @inventory @external_resource |> File.read!() |> JSON.decode!()

  for %{"capability" => "stt"} = item <- @inventory do
    @tag :stt_lookup
    test "#{item["provider"]} #{item["model"]} has no fallback for an unknown model" do
      input = unquote(Macro.escape(Map.take(item, ~w(provider model options))))
      assert {:ok, selection} = CapabilitySelection.new(input, :speech_to_text, [])
      assert {:ok, adapter} = Registry.resolve_capability(selection.provider, :stt)
      assert {:ok, ^adapter} = CapabilityCatalog.adapter(selection)

      assert {:ok, _} = CapabilityCatalog.speech_options(selection)

      bad = %{selection | model: selection.model <> "-not-listed"}

      assert {:error, _} =
               CapabilitySelection.new(Map.put(input, "model", bad.model), :speech_to_text, [])

      assert {:error, _} = CapabilityCatalog.speech_options(bad)
      assert {:error, _} = CapabilityCatalog.adapter(bad)
    end

    @tag :stt_prepare
    test "#{item["provider"]} #{item["model"]} rejects unknown IDs before credential lookup" do
      input = unquote(Macro.escape(Map.take(item, ~w(provider model options))))
      assert {:ok, selection} = CapabilitySelection.new(input, :speech_to_text, [])
      bad = %{selection | model: selection.model <> "-not-listed"}
      options = [credential_source: {TestTenantCredentialSource, {self(), %{}}}]

      assert {:error, :unsupported_speech_to_text_configuration} =
               SpeechProviderResolution.resolve_provider(bad, "tenant", options, :speech_to_text)

      refute_received {:tenant_credential_resolved, _, _, _}
    end

    @tag :stt_target
    test "#{item["provider"]} #{item["model"]} pins an installed target at planning" do
      input = unquote(Macro.escape(Map.take(item, ~w(provider model options))))
      assert {:ok, selection} = CapabilitySelection.new(input, :speech_to_text, [])
      assert {:ok, _} = SpeechProviderResolution.target(selection)

      assert {:error, _} =
               SpeechProviderResolution.target(%{
                 selection
                 | model: selection.model <> "-not-listed"
               })
    end
  end

  for {field, value} <- [vad: "invalid", provider_options: %{"model" => "flux-general-en"}] do
    @tag :stt_fields
    test "stream option lookup rejects unsupported #{field} on a reconstructed selection" do
      selection = %CapabilitySelection{
        kind: :speech_to_text,
        provider: "deepgram",
        model: "flux",
        credential_name: "default",
        options: %{"encoding" => "linear16", "sample_rate" => 16_000},
        provider_options: %{},
        vad: true
      }

      assert {:ok, _} = CapabilityCatalog.speech_options(selection)
      changed = Map.replace!(selection, unquote(field), unquote(Macro.escape(value)))
      assert {:error, _} = CapabilityCatalog.speech_options(changed)
    end
  end

  test "the saved English language is selectable without adding a wire hint" do
    alias Vxpipe.CallEngine.Speech.{ConversationLanguages, ModelLanguages}
    assert {:ok, %{id: "flux-general-multi"}} = Offerings.for_selection(:stt, "deepgram", "flux")

    assert %{default: "en", values: ["en"], multiple: false} =
             ModelLanguages.descriptor(:stt, "deepgram", "flux-general-en")

    assert ConversationLanguages.resolve(["en", "es"], :stt, "deepgram", "flux-general-en") == []
    assert ConversationLanguages.resolve(["en", "es"], :stt, "deepgram", "flux") == ["en", "es"]
  end

  test "saved Flux selections keep their own language rules and discovery stays exact" do
    for {id, codes, model, hints} <- [
          {"flux", [], "flux-general-multi", []},
          {"flux", ["en"], "flux-general-en", []},
          {"flux", ["es"], "flux-general-multi", ["es"]},
          {"flux-general-en", ["en"], "flux-general-en", []},
          {"flux-general-multi", ["en"], "flux-general-multi", ["en"]}
        ] do
      selection = RecognitionFixture.selection("deepgram", id, languages: codes)
      assert {:ok, STTSession} = CapabilityCatalog.adapter(selection)
      assert {:ok, STTSession} = SpeechProviderResolution.target(selection)
      assert {:ok, options} = CapabilityCatalog.speech_options(selection)
      assert Keyword.fetch!(options, :model) == model
      assert Keyword.get(options, :language_hints, []) == hints
    end

    assert {:error, _} = Offerings.resolve(:stt, "deepgram", "flux")
    assert {:ok, installed} = Offerings.installed(:stt, "deepgram")
    assert Enum.map(Enum.filter(installed, & &1.default), & &1.id) == ["flux-general-multi"]
    assert {:ok, descriptor} = STTSession.configure(encoding: :linear16, sample_rate: 16_000)
    assert descriptor.usage_identity.model == "flux-general-en"
  end
end

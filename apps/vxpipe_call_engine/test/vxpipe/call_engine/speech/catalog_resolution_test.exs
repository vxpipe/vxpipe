defmodule Vxpipe.CallEngine.Speech.CatalogResolutionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{ModelCatalog, VoiceCatalog}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{Offerings, ResponsePath, TwoWay}
  alias Vxpipe.Providers.Registry

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @inventory @external_resource |> File.read!() |> JSON.decode!()
  @kinds %{"stt" => :stt, "tts" => :tts, "sts" => :sts}
  @fields %{stt: "speech_to_text", tts: "text_to_speech", sts: "speech_to_speech"}

  test "only speech-to-text models for finite audio offer agent transcription" do
    for %{"capability" => "stt", "provider" => provider, "model" => id} = item <- @inventory do
      assert {:ok, models} = ModelCatalog.models(provider, "speech_to_text")
      assert %{supports_agent_transcription: supported} = Enum.find(models, &(&1.id == id))
      assert supported == Map.fetch!(item, "supports_agent_transcription")
    end

    valid = %{provider: "morse_code", model: "morse"}
    assert {:ok, _} = CapabilitySelection.new(valid, :speech_to_text, ["speech_to_text"])
    claimed = Map.put(valid, :supports_agent_transcription, true)
    assert {:error, _} = CapabilitySelection.new(claimed, :speech_to_text, ["speech_to_text"])
  end

  test "each exact public key yields the installed adapter descriptor and authoring selection" do
    for {{provider, capability}, items} <-
          Enum.group_by(@inventory, &{&1["provider"], &1["capability"]}) do
      kind = Map.fetch!(@kinds, capability)
      field = Map.fetch!(@fields, kind)
      assert {:ok, adapter} = Registry.resolve_capability(provider, kind)
      assert {:ok, listed} = ModelCatalog.models(provider, field)

      if kind != :stt,
        do: refute(Enum.any?(listed, &Map.has_key?(&1, :supports_agent_transcription)))

      resolved =
        for item <- items do
          id = item["model"]
          assert {:ok, model} = Offerings.public_model(kind, provider, id)
          assert model.id == id
          assert model.default == item["default"]
          assert model.name == item["name"]
          assert Map.get(model, :requires_llm, false) == item["requires_llm"]
          assert {:error, _} = Offerings.public_model(kind, provider, id <> "-unlisted")
          assert_path(kind, provider, item)
          model
        end

      assert resolved == adapter.models()
      assert Enum.map(resolved, & &1.id) == Enum.map(listed, & &1.id)
    end
  end

  test "each installed speech agent publishes the transcript requirements of its selected session" do
    for %{"capability" => "sts", "provider" => provider, "model" => id} = item <- @inventory do
      assert {:ok, models} = ModelCatalog.models(provider, "speech_to_speech")
      model = Enum.find(models, &(&1.id == id))
      assert %{requires_input_stt: input, requires_output_stt: output} = model
      assert input == item["requires_input_stt"]
      assert output == item["requires_output_stt"]

      assert {:ok, offer} = Offerings.for_selection(:sts, provider, id)
      assert {:ok, descriptor} = offer.session.configure(model: id)
      assert descriptor.input_transcript? == not input
      assert descriptor.output_transcript? == not output
      assert descriptor.llm_reply? == model.requires_llm
      assert TwoWay.Profile.matches_descriptor?(offer.session, descriptor)
    end
  end

  test "Flow settings cannot turn off a native transcript" do
    for %{"capability" => "sts"} = item <- @inventory do
      input = Map.take(item, ~w(provider model options))
      assert {:ok, _} = CapabilitySelection.new(input, :speech_to_speech, ["speech_to_speech"])

      for field <- ["options", "provider_options"],
          key <- ["input_transcript", "output_transcript", "transcription"] do
        override = Map.update(input, field, %{key => false}, &Map.put(&1, key, false))

        assert {:error, _} =
                 CapabilitySelection.new(override, :speech_to_speech, ["speech_to_speech"])
      end
    end
  end

  test "saved profiles retain their own requirements and a Flow cannot author those facts" do
    assert {:ok, offer} = Offerings.for_selection(:sts, "morse_code", "morse-duplex")

    assert %{requires_input_stt: false, requires_output_stt: false, requires_llm: false} =
             Offerings.public_model(offer)

    assert {:ok, descriptor} = offer.session.configure([])
    assert TwoWay.Profile.matches_descriptor?(offer.session, descriptor)
    assert {:error, _} = Offerings.for_selection(:sts, "morse_code", "unlisted")

    selection = %{"provider" => "morse_code", "model" => "morse"}

    assert {:ok, _} = CapabilitySelection.new(selection, :speech_to_speech, ["speech_to_speech"])

    for key <- ~w(requires_input_stt requires_output_stt requires_llm) do
      assert {:error, _} =
               CapabilitySelection.new(
                 Map.put(selection, key, true),
                 :speech_to_speech,
                 ["speech_to_speech"]
               )
    end
  end

  test "selection aliases and private profiles do not become public model or voice lookups" do
    for {kind, provider, id} <- [
          {:stt, "deepgram", "flux"},
          {:tts, "deepgram", "flux-hannah-en"},
          {:sts, "morse_code", "morse-duplex"}
        ] do
      assert {:ok, _} = Offerings.for_selection(kind, provider, id)
      assert {:error, _} = Offerings.public_model(kind, provider, id)

      scope = %{provider: provider, capability: Map.fetch!(@fields, kind), model: id}
      assert {:error, :invalid_voice_scope} = VoiceCatalog.describe(scope)
    end
  end

  defp assert_path(:sts, provider, item) do
    selection = %{"provider" => provider, "model" => item["model"]}
    expected = if item["requires_llm"], do: :speech_with_llm, else: :native_speech
    assert ResponsePath.resolve(:speech_to_speech, selection) == expected
  end

  defp assert_path(_, _, _), do: :ok
end

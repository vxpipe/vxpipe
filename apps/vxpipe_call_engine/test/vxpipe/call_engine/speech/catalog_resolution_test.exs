defmodule Vxpipe.CallEngine.Speech.CatalogResolutionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{ModelCatalog, VoiceCatalog}
  alias Vxpipe.CallEngine.Speech.{Offerings, ResponsePath}
  alias Vxpipe.Providers.Registry

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @inventory @external_resource |> File.read!() |> JSON.decode!()
  @kinds %{"stt" => :stt, "tts" => :tts, "sts" => :sts}
  @fields %{stt: "speech_to_text", tts: "text_to_speech", sts: "speech_to_speech"}

  test "each exact public key yields the installed adapter descriptor and authoring selection" do
    for {{provider, capability}, items} <-
          Enum.group_by(@inventory, &{&1["provider"], &1["capability"]}) do
      kind = Map.fetch!(@kinds, capability)
      field = Map.fetch!(@fields, kind)
      assert {:ok, adapter} = Registry.resolve_capability(provider, kind)
      assert {:ok, listed} = ModelCatalog.models(provider, field)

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

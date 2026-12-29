defmodule Vxpipe.CallEngine.Speech.CredentialPolicyTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CapabilityCatalog, ModelCatalog}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{AlternateTwoWay.Tones, LocalBinding, Offerings}

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @inventory @external_resource |> File.read!() |> JSON.decode!()
  @kinds %{"stt" => :speech_to_text, "tts" => :text_to_speech, "sts" => :speech_to_speech}

  test "public provider, public model and saved selection agree on credentials" do
    for %{"provider" => provider, "model" => id, "capability" => capability} = item <- @inventory do
      kind = Map.fetch!(@kinds, capability)
      input = Map.take(item, ~w(provider model options))
      assert {:ok, selection} = CapabilitySelection.new(input, kind, [])
      required? = provider != "morse_code"
      assert CapabilityCatalog.credential_required?(selection) == required?
      assert ModelCatalog.credential_required?(provider, Atom.to_string(kind)) == required?
      assert ModelCatalog.credential_required?(provider, Atom.to_string(kind), id) == required?
      assert selection.credential_name == if(required?, do: "default", else: nil)
    end
  end

  test "only an admitted saved selection can use a selection-only local model" do
    assert {:ok, saved} =
             CapabilitySelection.new(
               %{provider: "morse", model: "morse-duplex"},
               :speech_to_speech,
               []
             )

    refute CapabilityCatalog.credential_required?(saved)
    assert CapabilityCatalog.credential_required?(%{saved | kind: :speech_to_text})
    assert CapabilityCatalog.credential_required?(%{saved | model: "unknown"})
    assert CapabilityCatalog.credential_required?(%{saved | provider: "fixture"})
    assert ModelCatalog.credential_required?("morse_code", "speech_to_speech", "morse-duplex")
    assert ModelCatalog.credential_required?("morse_code", "llm")
    assert ModelCatalog.credential_required?("morse_code", "unknown")
    assert ModelCatalog.credential_required?("morse", "speech_to_text")
  end

  test "credential selection preserves validation errors for malformed recognition languages" do
    for languages <- [nil, "en", [42], [%{"name" => "en"}]] do
      input = %{provider: "deepgram", model: "flux", languages: languages}
      assert {:error, _} = CapabilitySelection.new(input, :speech_to_text, [])
    end
  end

  test "non-speech fixture selections still have no tenant credential" do
    for {kind, model} <- [llm: "echo", decisions: "fixture"] do
      input = %{provider: "fixture", model: model}
      assert {:ok, selection} = CapabilitySelection.new(input, kind, [])
      assert is_nil(selection.credential_name)
      refute CapabilityCatalog.credential_required?(selection)

      assert {:error, _} =
               CapabilitySelection.new(Map.put(input, :credential_name, "saved"), kind, [])
    end
  end

  test "a local offering rejects any explicit credential field" do
    for kind <- Map.values(@kinds), name <- [nil, "default"] do
      input = %{provider: "morse_code", model: "morse", credential_name: name}
      assert {:error, _} = CapabilitySelection.new(input, kind, [])
    end
  end

  test "locality belongs to a particular host, model, variant and local protocol" do
    assert {:ok, [guest]} = Tones.offerings()
    assert LocalBinding.local?(guest)

    refute LocalBinding.local?(%{guest | provider: :morse_code})
    refute LocalBinding.local?(%{guest | id: "morse-duplex"})
    refute LocalBinding.local?(%{guest | model: Vxpipe.CallEngine.Speech.Models.MorseTTS})
    refute LocalBinding.local?(%{guest | variant: :duplex})

    assert {:ok, [remote]} = Offerings.installed(:tts, "morse_code_api")
    refute LocalBinding.local?(remote)
    refute LocalBinding.local?(%{remote | provider: :morse_code})
    assert {:ok, [flux | _]} = Offerings.installed(:stt, "deepgram")
    refute LocalBinding.local?(flux)
  end
end

defmodule Vxpipe.CallEngine.Flow.MorseIdentityTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.{Capabilities, CapabilitySelection}
  alias Vxpipe.CallEngine.{CapabilityCatalog, ModelCatalog}
  alias Vxpipe.Providers.{MorseCode, Registry}

  test "only the two current provider IDs are available for installation" do
    assert {:ok, MorseCode} = Registry.fetch("morse_code")
    assert {:ok, MorseCode} = Registry.fetch("morse_code_api")

    for other <- ["morse", "morsecode", "morsecode_api", "morse-code"] do
      assert {:error, :unsupported_provider} = Registry.fetch(other)
    end

    for kind <- ~w(speech_to_text text_to_speech) do
      assert {:ok, providers} = ModelCatalog.providers(kind)
      names = Map.new(providers, &{&1.id, &1.name})
      assert names["morse_code"] == "MorseCode Local"
      assert names["morse_code_api"] == "MorseCode API"
      refute Map.has_key?(names, "morse")
    end
  end

  for {kind, session} <- [
        {:speech_to_text, MorseCode.STTSession},
        {:text_to_speech, MorseCode.TTSSession},
        {:speech_to_speech, MorseCode.STSSession}
      ] do
    test "#{kind} keeps the released model and integration ID without credentials" do
      kind = unquote(kind)
      input = %{"provider" => "morse", "model" => "morse"}
      field = Atom.to_string(kind)
      assert {:ok, canonical} = Capabilities.canonical(%{field => input}, [])
      assert canonical == %{field => %{input | "provider" => "morse_code"}}
      assert {:ok, saved} = CapabilitySelection.new(input, kind, [])

      assert {:ok, ^saved} =
               CapabilitySelection.new(%{provider: "morse_code", model: "morse"}, kind, [])

      assert saved.provider == "morse_code"
      assert saved.model == "morse"
      assert saved.credential_name == nil
      assert :ok = CapabilityCatalog.validate(saved)

      assert {:error, :unsupported_capability} =
               CapabilityCatalog.validate(%{saved | credential_name: "saved"})

      assert {:ok, unquote(session)} = CapabilityCatalog.adapter(saved)

      assert CapabilitySelection.identity(saved, "tenant") ==
               CapabilitySelection.identity(%{saved | provider: "morse"}, "tenant")

      assert {:error, _} =
               CapabilitySelection.new(Map.put(input, "credential_name", "remote"), kind, [])
    end
  end

  test "the hidden local duplex selection cannot use a saved credential" do
    assert {:ok, saved} =
             CapabilitySelection.new(
               %{provider: "morse_code", model: "morse-duplex"},
               :speech_to_speech,
               []
             )

    assert :ok = CapabilityCatalog.validate(saved)

    assert {:error, :unsupported_capability} =
             CapabilityCatalog.validate(%{saved | credential_name: "saved"})
  end

  test "an old provider spelling only applies to speech provider fields" do
    fields = %{
      "llm" => %{"provider" => "morse"},
      :decisions => %{provider: "morse"},
      :text_to_speech => %{
        provider: "morse_code_api",
        model: "morse_v1",
        credential_name: "morse",
        options: %{voice: "morse"}
      },
      :speech_to_text => %{provider: "morse", model: "morse"}
    }

    assert {:ok, projected} = Capabilities.canonical(fields, [])
    assert projected == put_in(fields, [:speech_to_text, :provider], "morse_code")

    assert {:error, _} =
             CapabilitySelection.new(
               %{provider: "morse_code", model: "morse_stt_v1"},
               :speech_to_text,
               []
             )

    assert {:error, _} =
             CapabilitySelection.new(
               %{provider: "morse_code_api", model: "morse"},
               :speech_to_text,
               []
             )
  end
end

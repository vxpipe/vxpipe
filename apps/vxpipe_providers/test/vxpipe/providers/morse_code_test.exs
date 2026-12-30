defmodule Vxpipe.Providers.MorseCodeTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Providers.{MorseCode, Registry}

  test "one provider owns both Morse implementations without sharing capabilities" do
    assert {:ok, MorseCode} = Registry.fetch("morse_code")
    assert {:ok, MorseCode} = Registry.fetch("morse_code_api")

    for {id, profile, expected} <- [
          {"morse_code", :built_in,
           %{
             stt: MorseCode.STTSession,
             tts: MorseCode.TTSSession,
             sts: MorseCode.STSSession
           }},
          {"morse_code_api", :remote,
           %{
             credential: MorseCode.Remote.Credential,
             credential_validation: MorseCode.Remote.CredentialValidation,
             stt: MorseCode.Remote.STTSession,
             tts: MorseCode.Remote.TTSSession
           }}
        ] do
      assert MorseCode.capabilities(profile) == expected
      assert Registry.catalog()[id] == Enum.sort(Map.keys(expected))

      for {capability, implementation} <- expected do
        assert {:ok, ^implementation} = Registry.fetch_capability(id, capability)
      end
    end
  end

  test "local has no credential path and remote has no two-way or telephony fallback" do
    for {id, unsupported} <- [
          {"morse_code", [:credential, :credential_validation, :telephony]},
          {"morse_code_api", [:sts, :telephony]}
        ],
        capability <- unsupported do
      assert {:error, :unsupported_provider_capability} =
               Registry.fetch_capability(id, capability)
    end

    assert {:error, :unsupported_provider} = Registry.fetch_capability("morse-code", :stt)
  end
end

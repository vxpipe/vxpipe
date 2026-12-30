defmodule Vxpipe.CallEngine.Speech.VoiceOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.VoiceCatalog

  @synthesis "text_to_speech"
  @conversation "speech_to_speech"
  @brian %{id: "brian", name: "Brian", attributes: []}

  test "a documented voice takes precedence over cached names only on its owning offering" do
    account = %{@brian | name: "Account voice"}

    for id <- ~w(eleven_realtime_v1_mini eleven_realtime_v1_max) do
      scope = scope("elevenlabs", @conversation, id)
      assert {:ok, @brian} = VoiceCatalog.cached_get(scope, "brian", [account])
      assert {:ok, @brian} = VoiceCatalog.cached_get(scope, "brian", [])
      assert {:ok, @brian} = VoiceCatalog.get(scope, "brian", %{})
      assert {:ok, nil} = VoiceCatalog.cached_get(scope, "other", [account])
    end

    for id <- ~w(eleven_flash_v2_5 eleven_multilingual_v2) do
      scope = scope("elevenlabs", @synthesis, id)
      assert {:ok, ^account} = VoiceCatalog.cached_get(scope, "brian", [account])
      assert {:ok, nil} = VoiceCatalog.cached_get(scope, "brian", [])
    end

    unknown = scope("elevenlabs", @conversation, "eleven_realtime_v1_unknown")
    assert {:error, :invalid_voice_scope} = VoiceCatalog.cached_get(unknown, "brian", [account])
  end

  test "search, previews and locale filtering follow the selected voice catalog" do
    for {provider, model, search?, preview?} <- [
          {"soniox", "tts-rt-v2", false, false},
          {"inworld", "inworld-tts-2", true, true},
          {"sarvam", "bulbul:v4-flash", true, true},
          {"morse_code_api", "morse_v1", true, false},
          {"deepgram", "flux", true, false}
        ] do
      assert {:ok, descriptor} = VoiceCatalog.describe(scope(provider, @synthesis, model))
      assert descriptor.search == search?
      assert Map.get(descriptor, :preview, false) == preview?
      assert Map.has_key?(descriptor, :preview) == preview?
    end

    assert {:ok, %{filters: filters}} =
             VoiceCatalog.describe(scope("google", @conversation, "gemini-live-1"))

    language = Enum.find(filters, &(&1.key == "language"))
    assert Enum.any?(language.options, &(&1.value == "en-GB"))
  end

  defp scope(provider, capability, model),
    do: %{provider: provider, capability: capability, model: model}
end

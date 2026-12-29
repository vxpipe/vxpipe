defmodule Vxpipe.Providers.SpeechLabelsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Providers.{Registry, SpeechLabels}

  test "registered speech modules have scoped labels, including compound providers" do
    labels = Registry.speech_labels()
    assert labels[{:sts, Vxpipe.Providers.Google.DuplexSession}] == :google
    assert labels[{:sts, Vxpipe.Providers.FishAudio.LiveSession}] == :fish_audio
    assert labels[{:stt, Vxpipe.Providers.Deepgram.Flux}] == :deepgram
    assert labels[{:stt, Vxpipe.Providers.MorseCode.STTSession}] == :morse
    assert labels[{:tts, Vxpipe.Providers.MorseCode.Remote.TTSSession}] == :morse_code_api
    refute Map.has_key?(labels, {:stt, Vxpipe.Providers.MorseCode.Remote.TTSSession})
    refute Map.has_key?(labels, {:credential, Vxpipe.Providers.APIKeyCredential})

    assert Enum.all?(labels, fn {{kind, session}, label} ->
             kind in [:stt, :tts, :sts] and is_atom(session) and is_atom(label)
           end)
  end

  test "a shared module can have different owners in different capabilities" do
    assert SpeechLabels.build!([
             {:one, %{stt: Same}, %{}},
             {:two, %{tts: Same}, %{}}
           ]) == %{{:stt, Same} => :one, {:tts, Same} => :two}
  end

  test "overlapping owners fail in either order and aliases never add a capability" do
    a = {:one, %{stt: Shared}, %{}}
    b = {:two, %{stt: Second}, %{aliases: [stt: Shared]}}

    for declarations <- [
          [a, b],
          [b, a],
          [{:one, %{stt: Shared}, %{aliases: [sts: Additional]}}],
          [{:one, %{credential: Shared}, %{aliases: [credential: Additional]}}],
          [{:one, %{stt: Shared}, %{aliases: [stt: "external"]}}],
          [{:one, %{stt: Shared}, %{label: "external"}}]
        ] do
      assert_raise ArgumentError, fn -> SpeechLabels.build!(declarations) end
    end
  end
end

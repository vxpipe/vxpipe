defmodule Vxpipe.CallEngine.SpeechToTextOnsetRuntimeTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Provider.MorseCodeSTT.Session, as: MorseSession
  alias Vxpipe.CallEngine.Speech.ConversationalSTT
  alias Vxpipe.CallEngine.{CapabilityCatalog, SpeechToTextRuntime}

  test "both caller VAD settings compose conversational STT with the recognizer identity" do
    for vad <- [false, true] do
      assert {:ok, selection} =
               CapabilitySelection.new(
                 %{provider: "morse_code", model: "morse", vad: vad},
                 :speech_to_text,
                 ["speech_to_text"]
               )

      assert {:ok, selected, private} = SpeechToTextRuntime.provider({MorseSession, []}, [])

      assert {:ok, {ConversationalSTT, options}, composed_private} =
               SpeechToTextRuntime.conversation(selection, selected, private)

      assert Keyword.get(options, :provider) == MorseSession
      assert Keyword.get(options, :vad) == vad
      assert Keyword.get(composed_private, :recognizer) == MorseSession
      assert {:ok, descriptor} = ConversationalSTT.configure(options)
      assert descriptor.usage_identity.provider == :morse_code
      # Local VAD owns turn end; otherwise the recognizer's own endpoint does.
      assert descriptor.endpointing == if(vad, do: :local_gap, else: :provider_gap)
      assert descriptor.settings.vad == vad
      refute descriptor.finite_input?
    end
  end

  test "Scribe uses provider VAD commits independently of local VAD" do
    input = %{provider: "elevenlabs", model: "scribe_v2_realtime"}

    for fields <- [%{}, %{vad: false}, %{vad: true}] do
      assert {:ok, selection} =
               CapabilitySelection.new(Map.merge(input, fields), :speech_to_text, [
                 "speech_to_text"
               ])

      assert {:ok, options} = CapabilityCatalog.speech_options(selection)
      assert Keyword.fetch!(options, :commit_strategy) == :vad
    end
  end
end

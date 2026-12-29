defmodule Vxpipe.CallEngine.Speech.RecognitionMediaTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.Providers.{Cartesia, Soniox}

  test "a numeric 16000.0 keeps Soniox compatibility while Ink requires the integer" do
    for {provider, id, session, expected} <- [
          {"soniox", "stt-rt-v6", Soniox.STTSession, :ok},
          {"cartesia", "ink-2", Cartesia.STTSession, :error},
          {"cartesia", "ink-preview", Cartesia.STTSession, :error}
        ] do
      input = %{provider: provider, model: id, options: %{sample_rate: 16_000.0}}
      assert {^expected, _} = CapabilitySelection.new(input, :speech_to_text, [])
      assert {^expected, _} = session.configure(model: id, sample_rate: 16_000.0)
      assert {:ok, _} = session.configure(model: id, encoding: :linear16)

      assert {:error, _} =
               CapabilitySelection.new(
                 %{input | options: %{encoding: "linear16"}},
                 :speech_to_text,
                 []
               )
    end
  end
end

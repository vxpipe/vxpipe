defmodule Vxpipe.CallEngine.Integration.GoogleTextToSpeechTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.GeminiSynthesisContract
  alias Vxpipe.Providers.Google.{TTS, TTSSession}
  alias Vxpipe.Providers.LiveModels

  @moduletag :live_providers
  @moduletag :live_gemini
  @moduletag :capture_log
  @moduletag timeout: 60_000

  for {kind, tag} <- [
        {:tts, :live_gemini_flash_38},
        {:tts_lite, :live_gemini_flash_lite_38},
        {:tts_preview, :live_gemini_preview_31}
      ] do
    model = LiveModels.speech("google", kind)
    @tag tag
    @tag live_speech_model: model
    test "#{model} delivers credited 24 kHz PCM and a fresh Spanish utterance after interruption",
         %{
           live_speech_model: model
         } do
      {:ok, config} =
        TTS.new(
          api_key: System.fetch_env!("GEMINI_API_KEY"),
          model: model,
          voice: LiveModels.speech("google", :tts_voice)
        )

      usage = GeminiSynthesisContract.check(:google, model, TTSSession, config)
      # The replacement reply must contain at least one 20 ms frame of 24 kHz mono PCM.
      assert usage.generated_bytes >= div(24_000 * 2 * 20, 1_000)
    end
  end
end

defmodule Vxpipe.CallEngine.Integration.GoogleTextToSpeechTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.GeminiSynthesisContract
  alias Vxpipe.Providers.Google.{TTS, TTSSession}
  alias Vxpipe.Providers.LiveModels

  @moduletag :live_providers
  @moduletag :live_gemini
  @moduletag :capture_log
  @moduletag timeout: 60_000

  @tag live_speech_model: LiveModels.speech("google", :tts)
  test "Puck delivers credited 24 kHz PCM and a fresh Spanish utterance after interruption", %{
    live_speech_model: model
  } do
    {:ok, config} =
      TTS.new(
        api_key: System.fetch_env!("GEMINI_API_KEY"),
        model: model,
        voice: LiveModels.speech("google", :tts_voice)
      )

    GeminiSynthesisContract.check(:google, model, TTSSession, config)
  end
end

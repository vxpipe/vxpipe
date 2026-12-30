defmodule Vxpipe.CallEngine.Integration.ZenmuxTextToSpeechTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.GeminiSynthesisContract
  alias Vxpipe.Providers.Zenmux.{TTS, TTSSession}
  alias Vxpipe.Providers.LiveModels

  @moduletag :live_providers
  @moduletag :live_zenmux
  @moduletag :capture_log
  @moduletag timeout: 60_000

  @tag live_speech_model: LiveModels.speech("zenmux", :tts)
  test "Puck delivers credited 24 kHz PCM and a fresh Spanish utterance after interruption", %{
    live_speech_model: model
  } do
    {:ok, config} =
      TTS.new(
        api_key: System.fetch_env!("ZENMUX_API_KEY"),
        model: model,
        voice: LiveModels.speech("zenmux", :tts_voice)
      )

    GeminiSynthesisContract.check(:zenmux, model, TTSSession, config)
  end
end

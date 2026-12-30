defmodule Vxpipe.CallEngine.Speech.LiveTTSProfileTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.LiveTTSProfile

  alias Vxpipe.Providers.{
    AssemblyAI,
    Cartesia,
    FishAudio,
    Inworld,
    MiniMax,
    Mistral,
    Sarvam,
    Soniox
  }

  for {name, tts, session, model} <- [
        {:assemblyai, AssemblyAI.TTS, AssemblyAI.TTSSession, "assemblyai-tts-1"},
        {:cartesia, Cartesia.TTS, Cartesia.TTSSession, "sonic-3.6"},
        {:fish_audio, FishAudio.TTS, FishAudio.TTSSession, "s2.1-pro"},
        {:inworld, Inworld.TTS, Inworld.TTSSession, "inworld-tts-2"},
        {:minimax, MiniMax.TTS, MiniMax.TTSSession, "speech-2.8-turbo"},
        {:mistral, Mistral.TTS, Mistral.TTSSession, "voxtral-mini-tts-3-0"},
        {:sarvam, Sarvam.TTS, Sarvam.TTSSession, "bulbul:v4-flash"},
        {:soniox, Soniox.TTS, Soniox.TTSSession, "tts-rt-v2"}
      ] do
    test "#{name} prepares the same 24 kHz format for live synthesis and playback" do
      {config, options, descriptor} =
        LiveTTSProfile.prepare(
          unquote(name),
          unquote(tts),
          unquote(session),
          credentials(unquote(name))
        )

      assert config.model == unquote(model)
      assert config.sample_rate == 24_000
      assert Keyword.fetch!(options, :sample_rate) == 24_000
      assert Keyword.fetch!(options, :model) == config.model
      assert Keyword.fetch!(options, :voice) == config.voice
      refute Keyword.has_key?(options, :api_key)
      assert %{channels: 1, encoding: :linear16, sample_rate: 24_000} = descriptor.format
      assert %{provider: unquote(name), model: unquote(model)} = descriptor.usage_identity

      check_language(unquote(name), config, options)
    end
  end

  test "the international MiniMax wire probe requests the format it decodes" do
    {config, _, _} =
      LiveTTSProfile.prepare(:minimax, MiniMax.TTS, MiniMax.TTSSession, api_key: "offline")

    assert %{
             model: "speech-2.8-turbo",
             subtitle_enable: true,
             audio_setting: %{sample_rate: 24_000, channel: 1, format: "pcm"}
           } = MiniMax.TTS.start_message(config)
  end

  defp credentials(:soniox), do: [api_key: "offline", region: "us"]
  defp credentials(_), do: [api_key: "offline"]

  defp check_language(provider, config, options) when provider in [:soniox, :sarvam] do
    assert is_binary(config.language)
    assert Keyword.fetch!(options, :language) == config.language
  end

  defp check_language(_, _, _), do: :ok
end

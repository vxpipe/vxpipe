defmodule Vxpipe.Providers.Google.TTSTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Providers.Google.{TTS, TTSStream}
  alias Vxpipe.CallEngine.{CapabilityCatalog, TextToSpeechRuntime}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.Providers.Registry

  test "new Google selections use Flash first, and saved models keep their own request and usage" do
    assert {:ok, models} = Vxpipe.CallEngine.ModelCatalog.models("google", "text_to_speech")

    assert Enum.map(models, &{&1.id, &1.default}) == [
             {"gemini-3.8-flash-tts", true},
             {"gemini-3.8-flash-lite-tts", false},
             {"gemini-3.1-flash-tts-preview", false}
           ]

    assert {:ok, default} = Vxpipe.Providers.Google.TTSSession.configure([])
    assert default.settings.model == "gemini-3.8-flash-tts"

    for %{id: model} <- models do
      options = [model: model, voice: "Puck", language: "es-MX"]
      assert {:ok, descriptor} = Vxpipe.Providers.Google.TTSSession.configure(options)
      assert descriptor.usage_identity.model == model
      assert {:ok, config} = TTS.new([api_key: "offline"] ++ options)

      assert %{
               model: ^model,
               input: "Hola.",
               stream: true,
               generation_config: %{speech_config: [%{voice: "Puck", language: "es-MX"}]}
             } = TTS.request_body(config, "Hola.")
    end
  end

  test "Flash-Lite skips unsupported Thai and retains the next supported preference" do
    alias Vxpipe.CallEngine.Speech.ConversationLanguages
    prefs = ["th-TH", "en-US"]

    assert ConversationLanguages.resolve(prefs, :tts, "google", "gemini-3.8-flash-tts") == [
             "th-TH"
           ]

    assert ConversationLanguages.resolve(prefs, :tts, "google", "gemini-3.8-flash-lite-tts") == [
             "en-US"
           ]

    assert ConversationLanguages.resolve(prefs, :tts, "google", "gemini-3.1-flash-tts-preview") ==
             ["th-TH"]
  end

  test "a voice selection yields the dedicated streaming TTS request and fixed PCM format" do
    assert {:ok, config} = TTS.new(api_key: "synthetic-key", voice: "Kore")
    refute inspect(config) =~ "synthetic-key"

    assert {:ok, public} =
             TTS.public_options(model: "gemini-3.8-flash-tts", voice: "Kore")

    assert public.sample_rate == 24_000

    assert TTS.request_body(config, "Hello") == %{
             model: "gemini-3.8-flash-tts",
             input: "Hello",
             response_format: %{type: "audio"},
             generation_config: %{speech_config: [%{voice: "Kore"}]},
             stream: true
           }

    assert {:error, :invalid_configuration} = TTS.new(api_key: "synthetic-key", model: "gemini")
    assert {:error, :invalid_configuration} = TTS.new(api_key: "synthetic-key", voice: "")
    assert {:error, :invalid_text} = TTS.validate_text(" ")
  end

  test "fragmented SSE yields bounded PCM and requires a completed interaction" do
    pcm = <<1, 0, 2, 0>>

    audio =
      JSON.encode!(%{
        "event_type" => "step.delta",
        "delta" => %{"type" => "audio", "data" => Base.encode64(pcm), "mime_type" => "audio/l16"}
      })

    completed =
      JSON.encode!(%{
        "event_type" => "interaction.completed",
        "interaction" => %{"status" => "completed"}
      })

    stream = "data: #{audio}\n\ndata: #{completed}\n\n"
    {first, second} = :erlang.split_binary(stream, 17)

    assert {:ok, state, []} = TTSStream.feed(TTSStream.new(), first)
    assert {:ok, state, [{:audio, ^pcm}, :completed]} = TTSStream.feed(state, second)
    assert :ok = TTSStream.finish(state)
    assert {:error, :incomplete_stream} = TTSStream.finish(TTSStream.new())

    assert {:error, :invalid_stream} =
             TTSStream.feed(TTSStream.new(), String.replace(stream, "audio/l16", "audio/wav"))

    assert {:error, :invalid_stream} =
             TTSStream.feed(
               TTSStream.new(),
               "data: " <>
                 JSON.encode!(%{
                   "event_type" => "step.delta",
                   "delta" => %{"type" => "audio", "data" => "bad", "mime_type" => "audio/l16"}
                 }) <> "\n\n"
             )
  end

  test "the declared TTS capability accepts a call selection without exposing credentials" do
    assert {:ok, Vxpipe.Providers.Google.TTSSession} =
             Registry.fetch_capability("google", :tts)

    assert {:ok, selection} =
             CapabilitySelection.new(
               %{
                 provider: "google",
                 model: "gemini-3.1-flash-tts-preview",
                 options: %{"voice" => "Kore"}
               },
               :text_to_speech,
               ["text_to_speech"]
             )

    assert {:ok, Vxpipe.Providers.Google.TTSSession} = CapabilityCatalog.adapter(selection)
    assert {:ok, public} = CapabilityCatalog.speech_options(selection)
    assert public[:voice] == "Kore"
    assert {:ok, config} = TTS.new(Keyword.put(public, :api_key, "synthetic-key"))

    assert {:ok, {Vxpipe.Providers.Google.TTSSession, options}, private, descriptor} =
             TextToSpeechRuntime.provider(
               {Vxpipe.Providers.Google.TTSSession, config},
               enabled: true,
               maximum_requests: 2
             )

    assert options[:voice] == "Kore"
    assert private[:config] == config
    assert descriptor.usage_identity.provider == :google
    refute inspect(private) =~ "synthetic-key"
  end
end

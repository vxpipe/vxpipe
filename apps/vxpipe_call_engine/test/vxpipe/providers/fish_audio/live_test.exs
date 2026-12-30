defmodule Vxpipe.Providers.FishAudio.LiveTest do
  use ExUnit.Case, async: true
  alias Vxpipe.Providers.FishAudio.{Live, LiveSession, Protocol}
  alias Vxpipe.CallEngine.Speech.ConversationLanguages

  test "Live 3 has its own negotiated audio, language and reply source" do
    assert {:ok, config} = Live.new(api_key: "synthetic-fish", language: "es")
    refute inspect(config) =~ "synthetic-fish"
    assert Live.connection(config).url == "wss://api.fish.audio/v1/duplex/converse"
    assert Live.connection(config).headers == [{"authorization", "Bearer synthetic-fish"}]
    refute inspect(Live.connection(config)) =~ "synthetic-fish"

    assert {:ok,
            %{
              "type" => "session.start",
              "language" => "es",
              "voice" => %{"reference_id" => voice},
              "turns" => %{"transcription" => true, "eager" => false, "speech_started" => true},
              "playback" => %{"delay_ms" => delay},
              "audio" => %{"sample_rate" => 16_000, "output_sample_rate" => 24_000}
            } = message} = Protocol.decode(Live.start(config))

    assert is_integer(delay) and delay > 0
    assert voice == config.voice
    refute Map.has_key?(message, "tools")
    refute Map.has_key?(message, "model")

    assert ["es"] ==
             ConversationLanguages.resolve(["sw", "es-MX", "de"], :sts, "fish_audio", "live-3")

    assert {:ok, descriptor} = LiveSession.configure(language: "es")
    assert descriptor.response_start? and descriptor.barge_in == :provider

    assert descriptor.input_format.sample_rate == 16_000 and
             descriptor.format.sample_rate == 24_000

    for invalid <- [
          [voice: "alloy"],
          [model: "realtime-1-mini"],
          [turn_control: "external"],
          [language: "zz"],
          [tools: []],
          [transcription: false],
          [api_key: "unused"]
        ] do
      assert {:error, :invalid_configuration} = LiveSession.configure(invalid)
    end
  end

  test "negotiation fails closed on incoherent rates and unbounded limits" do
    start = %{
      "type" => "session.started",
      "seq" => 0,
      "audio" => %{
        "encoding" => "pcm_s16le",
        "sample_rate" => 16_000,
        "output_sample_rate" => 24_000
      },
      "limits" => %{
        "max_session_s" => 1800,
        "idle_s" => 30,
        "max_text_bytes" => 4096,
        "max_message_bytes" => 131_072,
        "max_held_bytes" => 8192,
        "max_held_s" => 15
      }
    }

    assert {:ok, %{text: 4096, message: 131_072, idle: 30, duration: 1800}} =
             Live.negotiate(start)

    for invalid <- [
          put_in(start, ["audio", "sample_rate"], 8000),
          put_in(start, ["audio", "output_sample_rate"], 16000),
          put_in(start, ["limits", "max_text_bytes"], 0),
          put_in(start, ["limits", "max_message_bytes"], 480),
          Map.put(start, "turns", %{"transcription" => false}),
          Map.delete(start, "limits")
        ] do
      assert {:error, _} = Live.negotiate(invalid)
    end
  end
end

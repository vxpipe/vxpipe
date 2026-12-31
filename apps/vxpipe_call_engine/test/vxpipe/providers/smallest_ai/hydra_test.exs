defmodule Vxpipe.Providers.SmallestAI.HydraTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Speech.{Offerings, TwoWay}
  alias Vxpipe.Providers.SmallestAI.{Hydra, HydraSession}

  test "Hydra owns barge-in and requests independent caller and played speech transcripts" do
    assert {:ok, [offer]} = Offerings.installed(:sts, "smallest_ai")
    assert offer.id == "hydra-v1.1"
    assert offer.session == HydraSession
    assert TwoWay.voice_catalog(offer) == Vxpipe.CallEngine.VoiceCatalog.NamedVoices
    assert {:ok, descriptor} = HydraSession.configure(model: offer.id)
    assert descriptor.barge_in == :provider
    assert descriptor.input_format.sample_rate == 16_000
    assert descriptor.format.sample_rate == 16_000
    assert descriptor.settings.voice == "zoe"
    refute descriptor.input_transcript? or descriptor.output_transcript? or descriptor.llm_reply?

    assert %{
             requires_input_stt: true,
             requires_output_stt: true,
             requires_streaming_agent_transcription: true
           } = Offerings.public_model(offer)

    for invalid <- [
          [voice: "sterling"],
          [model: "hydra"],
          [turn_control: "external"],
          [api_key: "unused"],
          [extra_brain: true]
        ] do
      assert {:error, _} = HydraSession.configure(invalid)
    end
  end

  test "only the upgrade carries authentication and the requested voice is validated" do
    assert {:ok, config} = Hydra.new(api_key: "synthetic-smallest", voice: "maya")
    assert config.voice == "maya"
    connection = Hydra.connection(config)
    assert connection.url == "wss://api.smallest.ai/waves/v1/s2s?model=hydra-v1.1"
    assert connection.headers == [{"authorization", "Bearer synthetic-smallest"}]
    refute inspect({config, connection}) =~ "synthetic-smallest"
    assert {:error, _} = Hydra.new(api_key: "synthetic-smallest", voice: "unlisted")
    assert {:error, _} = Hydra.new(api_key: "synthetic-smallest", url: "wss://example.test")
  end
end

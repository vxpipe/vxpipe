defmodule Vxpipe.CallEngine.SpeechWireIdentity do
  @moduledoc false

  alias Vxpipe.Providers.{AssemblyAI, Cartesia, Deepgram, ElevenLabs, FishAudio, Google, Inworld}
  alias Vxpipe.Providers.{MiniMax, Mistral, MorseCode, OpenAI, Rime, Sarvam, Soniox, Zenmux}

  # Extract only the model identifier. Private credentials must never appear in assertion output.
  def request(%AssemblyAI.STT{} = config), do: query(config, "speech_model")
  def request(%AssemblyAI.TTS{} = config), do: query(config, "model_id")
  def request(%Cartesia.STT{} = config), do: query(config, "model")
  def request(%Cartesia.TTS{} = config), do: first_frame(config)["model_id"]
  def request(%Deepgram.Flux{} = config), do: query(config, "model")
  def request(%Deepgram.FluxTextToSpeech{} = config), do: query(config, "model")
  def request(%ElevenLabs.Scribe{} = config), do: query(config, "model_id")
  def request(%ElevenLabs.TTS{} = config), do: query(config, "model_id")
  def request(%ElevenLabs.Realtime{} = config), do: ElevenLabs.Realtime.session(config)["model"]

  def request(%FishAudio.STT{} = config) do
    {"model", model} = List.keyfind(FishAudio.STT.connection_options(config).headers, "model", 0)
    model
  end

  # TTSRequest writes this header inside run/3. The loopback TTSTest checks it on the socket.
  def request(%FishAudio.TTS{} = config), do: config.model

  def request(%Vxpipe.Providers.SmallestAI.Hydra{} = config) do
    config
    |> Vxpipe.Providers.SmallestAI.Hydra.connection()
    |> Map.fetch!(:url)
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
    |> Map.fetch!("model")
  end

  def request(%FishAudio.Live{} = config),
    do: URI.parse(FishAudio.Live.connection(config).url).path

  def request(%FishAudio.Realtime{} = config) do
    {:ok, connection} = FishAudio.Realtime.connect(config, [])
    parameter(connection.url, "model")
  end

  def request(%Google.STT{} = config), do: Google.STT.setup(config)["setup"]["model"]
  def request(%Google.STS{} = config), do: Google.STS.setup(config)["setup"]["model"]
  def request(%Google.TTS{} = config), do: Google.TTS.request_body(config, "Hi").model

  def request(%Google.Duplex{} = config),
    do: JSON.decode!(Google.LiveInteractions.start(config, nil))["model"]

  def request(%Inworld.STT{} = config),
    do: JSON.decode!(Inworld.STT.setup(config))["transcribeConfig"]["modelId"]

  def request(%Inworld.TTS{} = config), do: first_frame(config)["create"]["modelId"]
  def request(%MiniMax.TTS{} = config), do: MiniMax.TTS.start_message(config).model
  def request(%Mistral.STT{} = config), do: query(config, "model")
  def request(%Mistral.TTS{} = config), do: query(config, "model")
  def request(%MorseCode.Remote.STT{} = config), do: query(config, "model_id")
  def request(%MorseCode.Remote.TTS{} = config), do: query(config, "model_id")

  def request(%OpenAI.GPTLive{} = config),
    do: OpenAI.GPTLive.start(config, [])["session"]["model"]

  def request(%Rime.TTS{} = config), do: query(config, "modelId")
  def request(%Sarvam.STT{} = config), do: query(config, "model")
  def request(%Sarvam.TTS{} = config), do: query(config, "model")
  def request(%Soniox.STT{} = config), do: JSON.decode!(Soniox.STT.start_payload(config))["model"]
  def request(%Soniox.TTS{} = config), do: first_frame(config)["model"]
  def request(%Zenmux.TTS{} = config), do: Zenmux.TTS.request_body(config, "Hi").model

  defp first_frame(%codec{} = config) do
    [frame | _] = codec.open_utterance(config, "context", "Hi")
    JSON.decode!(frame)
  end

  defp query(%codec{} = config, key),
    do: parameter(codec.connection_options(config).url, key)

  defp parameter(url, key),
    do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!(key)
end

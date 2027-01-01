defmodule Vxpipe.Providers.FishAudio.TTSSession do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.TTSProvider
  @behaviour Vxpipe.CallEngine.Speech.ContextTTSProvider

  alias Vxpipe.CallEngine.Speech.{ContextTTSProvider, ContextTTSSession, Synthesis}
  alias Vxpipe.Providers.FishAudio.{Protocol, TTS, TTSSocket}

  defdelegate offerings(), to: TTS

  @impl true
  defdelegate models(), to: Vxpipe.Providers.FishAudio.TTS

  @impl true
  def configure(options) do
    with {:ok, offer} <- TTS.offering(options), do: Synthesis.configure(offer, options)
  end

  @impl true
  def start_link(options), do: ContextTTSSession.start_link(options, __MODULE__, 1_500)
  @impl true
  defdelegate speak(pid, reference, text), to: ContextTTSSession
  @impl true
  defdelegate cancel(pid, reference, playback), to: ContextTTSSession
  @impl true
  defdelegate close(pid), to: ContextTTSSession

  @impl true
  defdelegate validate_text(text), to: TTS

  @impl true
  def request_configuration(config), do: ContextTTSProvider.configuration(__MODULE__, config)

  def stream,
    do:
      ContextTTSProvider.stream(TTS, :untimed_socket,
        socket: TTSSocket,
        interruption: :drain_context
      )

  @impl true
  def connection_options(config),
    do: %{
      url: config.endpoint,
      headers: [
        {"authorization", "Bearer " <> config.api_key},
        {"model", Vxpipe.CallEngine.Speech.Offering.upstream(TTS, config.model)}
      ]
    }

  @impl true
  def receive_timeout, do: 30_000
  @impl true
  def finish_text_after, do: 1_000

  @impl true
  def credit_bytes(_rate), do: 8192

  @impl true
  def new_context_id, do: {:ok, Base.encode16(:crypto.strong_rand_bytes(12))}

  @impl true
  def open_utterance(config, context, text) do
    [start | rest] = TTS.messages(config, text)
    [{:append, context, encode(start)} | Enum.map(rest, &encode/1)]
  end

  @impl true
  def close_utterance(_, context), do: {:finish, context, encode(%{event: "stop"})}
  @impl true
  def cancel_utterance(_, _), do: nil
  @impl true
  def close_socket(_), do: nil
  @impl true
  def keepalive_payload(_, _), do: nil
  @impl true
  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) > 0 and rem(byte_size(audio), 2) == 0,
      do: {:audio, audio}

  def validate_audio(_), do: {:error, :invalid_audio}

  defp encode(message) do
    {:binary, bytes} = Protocol.frame(message)
    bytes
  end
end

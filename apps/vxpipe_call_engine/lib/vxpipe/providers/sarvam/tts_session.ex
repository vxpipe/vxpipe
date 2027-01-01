defmodule Vxpipe.Providers.Sarvam.TTSSession do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.TTSProvider
  @behaviour Vxpipe.CallEngine.Speech.ContextTTSProvider

  alias Vxpipe.CallEngine.Speech.{ContextTTSProvider, ContextTTSSession, Synthesis}
  alias Vxpipe.Providers.Sarvam.{TTS, TTSSocket}

  defdelegate offerings(), to: TTS

  @impl true
  defdelegate models(), to: Vxpipe.Providers.Sarvam.TTS

  @impl true
  def configure(options) do
    with {:ok, offer} <- TTS.offering(options), do: Synthesis.configure(offer, options)
  end

  @impl true
  def start_link(options), do: ContextTTSSession.start_link(options, __MODULE__)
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
  defdelegate connection_options(config), to: TTS
  @impl true
  def receive_timeout, do: 15_000

  @impl true
  def configure_socket(config), do: JSON.encode!(TTS.configuration(config))
  @impl true
  def new_context_id, do: {:ok, Base.encode16(:crypto.strong_rand_bytes(12))}
  @impl true
  def open_utterance(_config, context, text) do
    [first | rest] = TTS.frames(text)
    [{:append, context, JSON.encode!(first)} | Enum.map(rest, &JSON.encode!/1)]
  end

  @impl true
  def close_utterance(_config, _context), do: JSON.encode!(%{type: "flush"})
  @impl true
  def cancel_utterance(_config, _context), do: nil
  @impl true
  def close_socket(_config), do: nil
  @impl true
  def keepalive_payload(_config, _id), do: JSON.encode!(%{type: "ping"})
  @impl true
  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) > 0 and rem(byte_size(audio), 2) == 0,
      do: {:audio, audio}

  def validate_audio(_), do: {:error, :invalid_audio}
end

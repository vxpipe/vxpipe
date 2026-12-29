defmodule Vxpipe.Providers.AssemblyAI.TTSSession do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.TTSProvider
  @behaviour Vxpipe.CallEngine.Speech.ContextTTSProvider
  alias Vxpipe.CallEngine.Speech.{ContextTTSProvider, ContextTTSSession, Synthesis}
  alias Vxpipe.Providers.AssemblyAI.{TTS, TTSSocket}

  defdelegate offerings(), to: TTS

  def stream,
    do:
      ContextTTSProvider.stream(TTS, :word, socket: TTSSocket, readiness: :provider_acknowledged)

  @impl true
  defdelegate models(), to: TTS

  @impl true
  def configure(options) do
    with {:ok, offer} <- TTS.offering(options),
         {:ok, public} <- TTS.public_options(offer, options),
         do: Synthesis.describe(offer, public)
  end

  @impl true
  def start_link(options),
    do: ContextTTSSession.start_link(options, __MODULE__, {TTSSocket, 1500})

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

  @impl true
  defdelegate connection_options(config), to: TTS
  @impl true
  def new_context_id, do: {:ok, Base.encode16(:crypto.strong_rand_bytes(12))}
  @impl true
  def open_utterance(_config, context, text),
    do: [
      {:generate, context, JSON.encode!(%{type: "Generate", text: text})},
      ~s({"type":"Flush"})
    ]

  @impl true
  def close_utterance(_config, _context), do: ~s({"type":"Flush"})
  @impl true
  def cancel_utterance(_config, context), do: {:cancel, context, ~s({"type":"Cancel"})}
  @impl true
  def close_socket(_config), do: ~s({"type":"Terminate"})
  @impl true
  def keepalive_payload(_config, _context), do: ~s({"type":"KeepAlive"})
  @impl true
  def validate_audio(pcm)
      when is_binary(pcm) and byte_size(pcm) in 2..1_048_576 and rem(byte_size(pcm), 2) == 0,
      do: {:audio, pcm}

  def validate_audio(_), do: {:error, :invalid_audio}
end

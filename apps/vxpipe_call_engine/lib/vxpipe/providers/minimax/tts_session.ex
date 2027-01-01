defmodule Vxpipe.Providers.MiniMax.TTSSession do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.TTSProvider
  @behaviour Vxpipe.CallEngine.Speech.ContextTTSProvider

  alias Vxpipe.CallEngine.Speech.{ContextTTSProvider, ContextTTSSession, Synthesis}
  alias Vxpipe.Providers.MiniMax.{TTS, TTSSocket}

  defdelegate offerings(), to: TTS

  @impl true
  defdelegate models(), to: Vxpipe.Providers.MiniMax.TTS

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
      ContextTTSProvider.stream(TTS, :word, socket: TTSSocket, readiness: :provider_acknowledged)

  @impl true
  def connection_options(config),
    do: %{
      url: config.endpoint,
      headers: [{"authorization", "Bearer " <> config.api_key}],
      start_message: TTS.start_message(config),
      sample_rate: config.sample_rate
    }

  @impl true
  def receive_timeout, do: 10_000

  # Preserve 100 ms credits even when the server coalesces a whole phrase.
  @impl true
  def credit_bytes(rate), do: div(rate, 10) * 2

  @impl true
  def new_context_id, do: {:ok, Base.encode16(:crypto.strong_rand_bytes(12))}

  @impl true
  def open_utterance(config, context, text) do
    [
      {:append, context, JSON.encode!(%{event: "task_continue", text: text})},
      close_utterance(config, context)
    ]
  end

  @impl true
  def close_utterance(_, _), do: JSON.encode!(%{event: "task_flush"})

  @impl true
  def cancel_utterance(_, context), do: {:cancel, context, JSON.encode!(%{event: "task_cancel"})}

  @impl true
  def close_socket(_), do: JSON.encode!(%{event: "task_finish"})

  @impl true
  def keepalive_payload(_, _), do: nil

  @impl true
  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) > 0 and rem(byte_size(audio), 2) == 0,
      do: {:audio, audio}

  def validate_audio(_), do: {:error, :invalid_audio}
end

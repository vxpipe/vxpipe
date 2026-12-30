defmodule Vxpipe.Providers.MorseCode.Remote.TTSSession do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.TTSProvider
  @behaviour Vxpipe.CallEngine.Speech.ContextTTSProvider
  alias Vxpipe.CallEngine.Speech.{ContextTTSProvider, ContextTTSSession, Synthesis}
  alias Vxpipe.Providers.MorseCode.Remote.TTS

  defdelegate offerings(), to: TTS
  def stream, do: ContextTTSProvider.stream(TTS, :untimed_control, interruption: :drain_context)

  @impl true
  defdelegate models(), to: TTS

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

  @impl true
  defdelegate connection_options(config), to: TTS
  @impl true
  defdelegate new_context_id(), to: TTS
  @impl true
  defdelegate open_utterance(config, context, text), to: TTS
  @impl true
  defdelegate close_utterance(config, context), to: TTS
  # This protocol already closes the flushed context when submitting an utterance.
  # Cancellation fences local output while the accepted flush drains to its final.
  @impl true
  def cancel_utterance(_config, _context), do: nil
  @impl true
  defdelegate close_socket(config), to: TTS
  @impl true
  defdelegate keepalive_payload(config, context), to: TTS
  @impl true
  defdelegate decode_frame(payload), to: TTS
  @impl true
  defdelegate validate_audio(audio), to: TTS
end

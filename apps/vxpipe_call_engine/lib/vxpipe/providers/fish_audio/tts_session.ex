defmodule Vxpipe.Providers.FishAudio.TTSSession do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.TTSProvider
  @behaviour Vxpipe.CallEngine.Speech.RequestTTSProvider

  alias Vxpipe.CallEngine.Speech.{RequestTTSProvider, RequestTTSSession, Synthesis}
  alias Vxpipe.Providers.FishAudio.TTS

  defdelegate offerings(), to: TTS

  @impl true
  defdelegate models(), to: Vxpipe.Providers.FishAudio.TTS

  @impl true
  def configure(options) do
    with {:ok, offer} <- TTS.offering(options), do: Synthesis.configure(offer, options)
  end

  @impl true
  def start_link(options), do: RequestTTSSession.start_link(options, __MODULE__)
  @impl true
  defdelegate speak(pid, reference, text), to: RequestTTSSession
  @impl true
  defdelegate cancel(pid, reference, playback), to: RequestTTSSession
  @impl true
  defdelegate close(pid), to: RequestTTSSession

  @impl true
  defdelegate validate_text(text), to: TTS

  @impl true
  def request_configuration(config), do: RequestTTSProvider.configuration(__MODULE__, config)
end

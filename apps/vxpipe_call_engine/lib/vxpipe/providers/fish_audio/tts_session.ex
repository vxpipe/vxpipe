defmodule Vxpipe.Providers.FishAudio.TTSSession do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.TTSProvider
  @behaviour Vxpipe.CallEngine.Speech.RequestTTSProvider

  alias Vxpipe.CallEngine.Speech.{RequestTTSSession, Synthesis}
  alias Vxpipe.Providers.FishAudio.{TTS, TTSRequest}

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
  def request_configuration(%TTS{} = config) do
    with {:ok, descriptor} <- configure(TTS.settings(config)) do
      {:ok, descriptor, TTSRequest}
    end
  end

  def request_configuration(_config), do: {:error, :invalid_configuration}
end

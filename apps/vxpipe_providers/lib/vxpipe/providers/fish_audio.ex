defmodule Vxpipe.Providers.FishAudio do
  @moduledoc "Fish Audio's implemented Vxpipe service capabilities."
  @behaviour Vxpipe.Providers

  @impl true
  def id, do: "fish_audio"

  @impl true
  def capabilities do
    %{
      credential: Vxpipe.Providers.APIKeyCredential,
      sts: Vxpipe.Providers.FishAudio.RealtimeSession,
      stt: Vxpipe.Providers.FishAudio.STTSession,
      tts: Vxpipe.Providers.FishAudio.TTSSession
    }
  end
end

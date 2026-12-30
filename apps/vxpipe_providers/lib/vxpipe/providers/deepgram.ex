defmodule Vxpipe.Providers.Deepgram do
  @moduledoc "Deepgram's declared Vxpipe capabilities."
  @behaviour Vxpipe.Providers

  @impl true
  def id, do: "deepgram"

  @impl true
  def language_catalog, do: __MODULE__.LanguageCatalog

  @impl true
  def capabilities do
    %{
      credential: Vxpipe.Providers.Deepgram.Credential,
      credential_validation: Vxpipe.Providers.Deepgram.CredentialValidation,
      stt: Vxpipe.Providers.Deepgram.STTSession,
      tts: Vxpipe.Providers.Deepgram.TTSSession
    }
  end

  @impl true
  def speech_telemetry, do: %{aliases: [stt: __MODULE__.Flux]}
end

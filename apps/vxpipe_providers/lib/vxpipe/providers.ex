defmodule Vxpipe.Providers do
  @moduledoc "Manifest contract for provider-owned, optional capabilities."

  @type capability ::
          :credential
          | :credential_validation
          | :stt
          | :tts
          | :sts
          | :llm
          | :telephony
          | :decisions

  @callback id() :: String.t()
  @callback capabilities() :: %{optional(capability()) => module()}

  @callback speech_telemetry() :: Vxpipe.Providers.SpeechLabels.settings()
  @callback language_catalog() :: module() | nil
  @optional_callbacks speech_telemetry: 0, language_catalog: 0
end

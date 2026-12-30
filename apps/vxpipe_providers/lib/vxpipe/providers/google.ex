defmodule Vxpipe.Providers.Google do
  @moduledoc "Google AI Studio's declared Vxpipe capabilities."
  @behaviour Vxpipe.Providers

  @impl true
  def id, do: "google"

  @impl true
  def capabilities do
    %{
      llm: Vxpipe.AgentRuntime.Provider.ReqLLM,
      credential: Vxpipe.Providers.Google.Credential,
      credential_validation: Vxpipe.Providers.Google.CredentialValidation,
      stt: Vxpipe.Providers.Google.STTSession,
      sts: Vxpipe.Providers.Google.Speech,
      tts: Vxpipe.Providers.Google.TTSSession,
      decisions: Vxpipe.Providers.Google.Decisions
    }
  end

  @impl true
  def speech_telemetry,
    do: %{aliases: [sts: __MODULE__.STSSession, sts: __MODULE__.DuplexSession]}
end

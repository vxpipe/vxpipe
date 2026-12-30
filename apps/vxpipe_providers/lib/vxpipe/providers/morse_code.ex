defmodule Vxpipe.Providers.MorseCode do
  @moduledoc "Built-in and remote Morse sessions, selected by their registered profile."
  @behaviour Vxpipe.Providers.Profiled

  @impl true
  def capabilities(:built_in) do
    %{
      stt: __MODULE__.STTSession,
      tts: __MODULE__.TTSSession,
      sts: __MODULE__.STSSession
    }
  end

  def capabilities(:remote) do
    %{
      credential: __MODULE__.Remote.Credential,
      credential_validation: __MODULE__.Remote.CredentialValidation,
      stt: __MODULE__.Remote.STTSession,
      tts: __MODULE__.Remote.TTSSession
    }
  end

  # The released operational label is independent of the saved provider ID
  # and of the distinct two-way and duplex usage identities.
  @impl true
  def speech_telemetry(:built_in) do
    %{
      label: :morse,
      aliases: [
        stt: Vxpipe.CallEngine.Provider.MorseCodeSTT.Session,
        tts: Vxpipe.CallEngine.Provider.MorseCodeTTS.Session,
        sts: Vxpipe.CallEngine.Provider.MorseCodeSTS.Session,
        sts: Vxpipe.CallEngine.Provider.MorseCodeDuplex.Session,
        sts: __MODULE__.DuplexSTSSession
      ]
    }
  end

  def speech_telemetry(:remote), do: %{}
end

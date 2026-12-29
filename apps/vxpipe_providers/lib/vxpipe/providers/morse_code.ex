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
end

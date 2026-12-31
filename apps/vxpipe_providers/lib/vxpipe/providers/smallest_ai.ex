defmodule Vxpipe.Providers.SmallestAI do
  @moduledoc "Smallest.ai credentials and the Hydra speech service."
  @behaviour Vxpipe.Providers

  @impl true
  def id, do: "smallest_ai"

  @impl true
  def capabilities do
    %{
      credential: Vxpipe.Providers.APIKeyCredential,
      credential_validation: __MODULE__.CredentialValidation,
      sts: __MODULE__.HydraSession
    }
  end

  def endpoint, do: "wss://api.smallest.ai/waves/v1/s2s?model=hydra-v1.1"
end

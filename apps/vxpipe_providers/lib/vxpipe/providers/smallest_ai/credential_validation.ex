defmodule Vxpipe.Providers.SmallestAI.CredentialValidation do
  @moduledoc "Check the Hydra upgrade without configuring a model or submitting audio."
  @behaviour Vxpipe.Providers.CredentialValidation

  alias Vxpipe.Providers.{APIKeyCredential, SmallestAI}

  @impl true
  def request(kind, payload) do
    with :ok <- APIKeyCredential.validate(kind, payload) do
      {:ok,
       [url: SmallestAI.endpoint(), headers: [{"authorization", "Bearer " <> payload["api_key"]}]]}
    end
  end
end

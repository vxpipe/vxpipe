defmodule Vxpipe.Providers.ElevenLabs.LanguageCatalog do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.LanguageFeed
  @behaviour LanguageFeed

  @impl true
  def access, do: :platform

  @impl true
  def fetch(_kind, payload, options),
    do:
      LanguageFeed.page(
        "https://api.elevenlabs.io/v1/models",
        [{"xi-api-key", payload["api_key"]}],
        options
      )

  @impl true
  def entries(rows),
    do: Enum.map(rows, &{Map.fetch!(&1, "model_id"), LanguageFeed.codes(&1, "language_id")})
end

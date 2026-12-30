defmodule Vxpipe.Providers.Deepgram.LanguageCatalog do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.LanguageFeed
  @behaviour LanguageFeed

  @impl true
  def access, do: :public

  @impl true
  def fetch(_kind, _payload, options),
    do: LanguageFeed.page("https://api.deepgram.com/v1/models", [], options)

  @impl true
  def entries(body) do
    for kind <- ~w(stt tts), row <- Map.fetch!(body, kind) do
      {kind <> ":" <> Map.fetch!(row, "canonical_name"), LanguageFeed.codes(row)}
    end
  end
end

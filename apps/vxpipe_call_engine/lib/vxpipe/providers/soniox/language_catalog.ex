defmodule Vxpipe.Providers.Soniox.LanguageCatalog do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.LanguageFeed
  @behaviour LanguageFeed

  @impl true
  def access, do: :platform

  @impl true
  def fetch(:all, payload, options) do
    with {:ok, stt} <- fetch(:stt, payload, options),
         {:ok, tts} <- fetch(:tts, payload, options),
         do: {:ok, stt ++ tts}
  end

  def fetch(kind, payload, options) when kind in [:stt, :tts] do
    path = if kind == :stt, do: "/v1/models", else: "/v1/tts-models"
    headers = [{"authorization", "Bearer " <> payload["api_key"]}]

    with {:ok, endpoints} <- Vxpipe.Providers.Soniox.endpoints(payload["region"]),
         do: LanguageFeed.page(endpoints.rest <> path, headers, options)
  end

  @impl true
  def entries(%{"models" => rows}),
    do: Enum.map(rows, &{Map.fetch!(&1, "id"), LanguageFeed.codes(&1, "code")})
end

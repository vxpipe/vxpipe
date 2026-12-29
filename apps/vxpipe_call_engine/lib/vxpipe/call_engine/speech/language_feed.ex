defmodule Vxpipe.CallEngine.Speech.LanguageFeed do
  @moduledoc "Provider-owned language metadata intersected with installed speech offerings."
  alias Vxpipe.CallEngine.Speech.{Offering, Offerings}
  alias Vxpipe.CallEngine.VoiceCatalog.HTTP
  alias Vxpipe.Providers.Registry

  @callback access() :: :public | :platform
  @callback fetch(:stt | :tts | :sts | :all, map(), keyword()) :: {:ok, list()} | {:error, atom()}
  @callback entries(term()) :: [{String.t(), [String.t()]}]

  @directions [:stt, :tts, :sts]
  @unavailable {:error, :language_catalog_unavailable}

  def supported?(provider, kind),
    do: kind in @directions and match?({:ok, _, _}, source(provider, kind))

  def fetch(provider, kind, credentials, options \\ []) do
    with {:ok, module, bodies} <- request(provider, kind, credentials, options),
         do: collect(module, bodies)
  end

  def fetch_pages(provider, credentials) do
    with {:ok, _module, bodies} <- request(provider, :all, credentials, []), do: {:ok, bodies}
  end

  defp request(provider, kind, credentials, options) do
    with {:ok, module, access} <- source(provider, kind),
         {:ok, payload} <- payload(access, provider, credentials),
         {:ok, bodies} <- module.fetch(kind, payload, options) do
      {:ok, module, bodies}
    end
  end

  def normalize(provider, bodies) do
    with {:ok, module, _} <- source(provider, :all), do: collect(module, bodies)
  end

  defp source(provider, kind) do
    with module when not is_nil(module) <- Registry.language_catalog(provider),
         true <- Offering.implements?(module, access: 0, fetch: 3, entries: 1),
         access when access in [:public, :platform] <-
           access(module.access(), installed?(provider, kind)) do
      {:ok, module, access}
    else
      _ -> @unavailable
    end
  end

  defp installed?(provider, :all), do: Enum.any?(@directions, &installed?(provider, &1))
  defp installed?(provider, kind), do: match?({:ok, [_ | _]}, Offerings.installed(kind, provider))

  @doc false
  def access(:public, true), do: :public
  def access(:platform, true), do: :platform
  def access(_, _), do: :unavailable

  defp payload(:public, _, _), do: {:ok, %{}}
  defp payload(:platform, provider, credentials), do: credentials.(provider)

  defp collect(module, bodies) do
    entries = Enum.flat_map(bodies, &module.entries/1)
    catalog = Enum.group_by(entries, &elem(&1, 0), &elem(&1, 1))

    normalized =
      Map.new(catalog, fn {key, values} ->
        {key, values |> List.flatten() |> Enum.uniq() |> Enum.sort()}
      end)

    {:ok, normalized}
  rescue
    _ -> {:error, :invalid_language_catalog}
  end

  def page(url, headers, options) do
    with {:ok, body} <- HTTP.get(url, headers, %{}, options), do: {:ok, [body]}
  end

  def codes(row, field \\ nil) do
    values = Map.fetch!(row, "languages")
    codes = if field, do: Enum.map(values, &Map.fetch!(&1, field)), else: values
    true = is_list(codes) and Enum.all?(codes, &is_binary/1)
    codes
  end
end

defmodule Vxpipe.Providers.Google.Voices do
  @moduledoc "Credential-scoped prebuilt voices for turn-based Gemini Live."
  alias Vxpipe.CallEngine.VoiceCatalog.{HTTP, Query}
  alias Vxpipe.CallEngine.Speech.Models.GeminiLive
  @endpoint "https://generativelanguage.googleapis.com/v1beta/voices"

  def language_codes(locales), do: locales
  def filters, do: [%{key: "language", label: "Language", type: "language"}]

  def list(_scope, query, payload, options) do
    params =
      %{
        "type" => "prebuilt",
        "page_size" => Query.page_size(),
        "page_token" => query.cursor,
        "search" => query.search,
        "language_code" => query.filters["language"]
      }
      |> Map.reject(fn {_, value} -> value in [nil, ""] end)

    with {:ok, headers} <- headers(payload),
         {:ok, body} <- HTTP.get(@endpoint, headers, params, options),
         %{"voices" => rows} when is_list(rows) and length(rows) <= 50 <- body,
         cursor = body["next_page_token"] || body["nextPageToken"],
         true <- is_nil(cursor) or Query.text?(cursor, 2048),
         {:ok, voices} <- entries(rows) do
      {:ok, %{voices: voices, nextCursor: if(cursor != "", do: cursor)}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_voice_catalog_response}
    end
  end

  # Google's detail API is restricted to custom voices. Only accept an exact
  # prebuilt ID from the filtered list, even if a description also matched.
  def get(scope, id, payload, options) do
    if GeminiLive.preset?(id),
      do: lookup(scope, %{search: id, filters: %{}, cursor: nil}, payload, options, MapSet.new()),
      else: {:ok, nil}
  end

  defp lookup(scope, query, payload, options, seen) do
    with {:ok, page} <- list(scope, query, payload, options) do
      voice = Enum.find(page.voices, &(&1.id == query.search))
      cursor = page.nextCursor

      cond do
        voice || is_nil(cursor) ->
          {:ok, voice}

        MapSet.size(seen) >= 3 or MapSet.member?(seen, cursor) ->
          {:error, :invalid_voice_catalog_response}

        true ->
          lookup(scope, %{query | cursor: cursor}, payload, options, MapSet.put(seen, cursor))
      end
    end
  end

  defp headers(payload) do
    case Vxpipe.Providers.APIKeyCredential.validate("api_key", payload) do
      :ok -> {:ok, [{"x-goog-api-key", Map.fetch!(payload, "api_key")}]}
      _ -> {:error, :voice_catalog_credentials_rejected}
    end
  end

  defp entries(rows) do
    Enum.reduce_while(Enum.reverse(rows), {:ok, []}, fn row, {:ok, acc} ->
      case entry(row) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, voice} -> {:cont, {:ok, [voice | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp entry(%{"type" => "prebuilt", "id" => id} = row) do
    name = row["display_name"] || row["displayName"] || id

    if GeminiLive.preset?(id) and Query.text?(name, 256) and name != "",
      do: {:ok, %{id: id, name: name, attributes: []}},
      else: {:error, :invalid_voice_catalog_response}
  end

  defp entry(%{"type" => type}) when type in ["prompted", "replicated"], do: {:ok, nil}
  defp entry(_), do: {:error, :invalid_voice_catalog_response}
end

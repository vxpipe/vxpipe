defmodule Vxpipe.CallEngine.VoiceCatalog do
  @moduledoc "On-demand authoring catalogs. Callers must resolve and authorize credentials first."
  alias Vxpipe.CallEngine.ModelCatalog
  alias Vxpipe.CallEngine.Speech.{Offering, Offerings, TwoWay}
  alias Vxpipe.CallEngine.VoiceCatalog.Query

  def validate(scope, operation) do
    with {:ok, _, adapter} <- resolve(scope) do
      case operation do
        {:get, id} -> if valid_id?(adapter, id), do: :ok, else: {:error, :invalid_voice_query}
        _ -> :ok
      end
    end
  end

  def describe(scope) do
    with {:ok, model, adapter} <- resolve(scope) do
      {:ok,
       %{
         providerName: ModelCatalog.provider_name(scope.provider),
         modelName: model.name,
         search: searchable?(adapter),
         filters: filters(adapter, scope)
       }
       |> Map.merge(if(preview?(adapter), do: %{preview: true}, else: %{}))}
    end
  end

  def list(scope, query, payload, options \\ []) do
    with {:ok, model, adapter} <- resolve(scope),
         {:ok, query} <- Query.parse(query, filters(adapter, scope)) do
      case adapter do
        :finite ->
          Query.page(
            Enum.map(model.voices.values, &Map.put(Map.take(&1, [:id, :name]), :attributes, [])),
            query
          )

        adapter ->
          adapter.list(scope, query, payload, options)
      end
    end
  end

  def get(scope, id, payload, options \\ []) do
    with {:ok, model, adapter} <- resolve(scope),
         true <- valid_id?(adapter, id) do
      case adapter do
        :finite ->
          {:ok,
           Enum.find_value(model.voices.values, fn voice ->
             if voice.id == id, do: Map.put(Map.take(voice, [:id, :name]), :attributes, [])
           end)}

        adapter ->
          adapter.get(scope, id, payload, options)
      end
    else
      false -> {:error, :invalid_voice_query}
      error -> error
    end
  end

  @doc "Read an authorized snapshot, preserving the selected catalog's built-in voices."
  def cached_get(scope, id, voices) do
    with {:ok, _, adapter} <- resolve(scope) do
      preset = if Offering.implements?(adapter, preset: 2), do: adapter.preset(scope, id)
      {:ok, preset || Enum.find(voices, &(&1.id == id))}
    end
  end

  defp searchable?(adapter),
    do: not Offering.implements?(adapter, searchable?: 0) or adapter.searchable?()

  defp preview?(adapter), do: Offering.implements?(adapter, preview: 4)

  def preview(scope, id, payload, options) do
    with {:ok, _, adapter} <- resolve(scope),
         true <- preview?(adapter),
         true <- Query.valid_id?(id) do
      adapter.preview(scope, id, payload, options)
    else
      _ -> {:error, :invalid_voice_query}
    end
  end

  defp resolve(%{provider: provider, capability: capability, model: id})
       when is_binary(provider) and is_binary(id) and
              capability in ["text_to_speech", "speech_to_speech"] do
    kind = if capability == "speech_to_speech", do: :sts, else: :tts

    with {:ok, offer} <- Offerings.resolve(kind, provider, id),
         model = Offerings.public_model(offer),
         adapter when adapter != :none <- adapter(offer, model) do
      {:ok, model, adapter}
    else
      _ -> {:error, :invalid_voice_scope}
    end
  end

  defp resolve(_), do: {:error, :invalid_voice_scope}
  defp adapter(_, %{voices: %{type: :list}}), do: :finite
  defp adapter(%{capability: :sts} = offer, _), do: TwoWay.voice_catalog(offer)
  defp adapter(%{capability: :tts} = offer, _), do: offer.protocol.speech_protocol().voice_catalog

  defp valid_id?(adapter, id) do
    if Offering.implements?(adapter, valid_id?: 1),
      do: adapter.valid_id?(id),
      else: Query.valid_id?(id)
  end

  defp filters(:finite, _scope), do: []

  defp filters(adapter, scope),
    do: Enum.map(adapter.filters(), &language_filter(&1, scope, adapter))

  defp language_codes(adapter, values) do
    if Offering.implements?(adapter, language_codes: 1) do
      adapter.language_codes(values)
    else
      values |> Enum.map(&(&1 |> String.split("-", parts: 2) |> hd())) |> Enum.uniq()
    end
  end

  defp language_filter(%{type: "language"} = filter, scope, adapter) do
    kind = if scope.capability == "speech_to_speech", do: :sts, else: :tts

    case Vxpipe.CallEngine.Speech.CatalogLanguages.descriptor(kind, scope.provider, scope.model) do
      %{values: [_ | _] = values} ->
        codes = language_codes(adapter, values)
        Map.put(filter, :options, Enum.map(codes, &%{value: &1, label: &1}))

      _ ->
        Map.put(filter, :options, [])
    end
  end

  defp language_filter(filter, _scope, _adapter), do: filter
end

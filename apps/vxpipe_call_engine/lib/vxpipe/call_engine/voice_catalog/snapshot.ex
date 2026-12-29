defmodule Vxpipe.CallEngine.VoiceCatalog.Snapshot do
  @moduledoc "Collects bounded normalized voice pages in a background job."
  alias Vxpipe.CallEngine.Speech.{Offering, Offerings}
  alias Vxpipe.CallEngine.VoiceCatalog

  def policy(%{provider: provider, capability: capability, model: id}) do
    sources = sources(provider)

    if List.keymember?(sources, {capability, id}, 0),
      do: elem(plan(sources), 0),
      else: :static
  end

  def policy(provider), do: provider |> sources() |> plan() |> elem(0)

  def fetch(provider, payload, options) do
    case plan(sources(provider)) do
      {{:cached, _}, {adapter, :all}} -> adapter.snapshot(payload, options)
      {{:cached, _}, {adapter, model}} -> pages(adapter, %{model: model}, payload, options)
      _ -> {:error, :invalid_voice_scope}
    end
  end

  defp sources(provider) do
    for kind <- [:tts, :sts],
        {:ok, offers} <- [Offerings.installed(kind, provider)],
        offer <- offers,
        adapter = VoiceCatalog.adapter(offer),
        Offering.implements?(adapter, catalog_policy: 0) do
      {{Atom.to_string(offer.rules.__struct__.selection_kind()), offer.id}, adapter}
    end
  end

  # The job only has a provider or credential key. A multi-model cache must
  # have a single adapter that explicitly knows how to collect every sibling.
  defp plan([]), do: {:static, nil}

  defp plan([{{_, id}, adapter} | others]) do
    same? = Enum.all?(others, fn {_, source} -> source == adapter end)
    combined? = Offering.implements?(adapter, snapshot: 2)

    with true <- shareable?(same?, others == [], combined?),
         {:cached, scope} = policy when scope in [:credential, :public] <-
           adapter.catalog_policy() do
      {policy, {adapter, if(combined?, do: :all, else: id)}}
    else
      _ -> {:live, nil}
    end
  end

  @doc false
  def shareable?(same_source?, one_model?, combined?),
    do: same_source? and (one_model? or combined?)

  @doc false
  def pages(adapter, scope, payload, options) do
    fetch_page = fn cursor ->
      adapter.list(scope, %{cursor: cursor, filters: %{}, search: ""}, payload, options)
    end

    collect(fetch_page, nil, MapSet.new(), [], 0)
  end

  defp collect(fetch, cursor, seen, acc, count) do
    with {:ok, page} <- fetch.(cursor) do
      count = count + length(page.voices)
      pages = [page.voices | acc]

      cond do
        count > 2000 ->
          :over_cap

        is_nil(page.nextCursor) ->
          {:ok, pages |> Enum.reverse() |> List.flatten() |> Enum.uniq_by(& &1.id)}

        MapSet.member?(seen, page.nextCursor) or MapSet.size(seen) >= 2000 ->
          {:error, :invalid_voice_catalog_response}

        true ->
          collect(fetch, page.nextCursor, MapSet.put(seen, page.nextCursor), pages, count)
      end
    end
  end
end

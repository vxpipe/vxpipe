defmodule Vxpipe.Console.ModelPricing.Snapshot do
  @moduledoc "Best-effort restart storage for each normalized public price catalog."
  alias Vxpipe.AgentRuntime.ProviderCatalogRepository
  alias Vxpipe.Console.ModelPricing.{Catalog, Feed}

  def load(repository, source) do
    with {:ok, %{value: value, checked_at: %DateTime{} = checked_at}} <-
           ProviderCatalogRepository.fetch(repository, key(source), format(source)),
         {:ok, %{"prices" => rows, "etag" => tag}} when is_list(rows) <- JSON.decode(value),
         {:ok, prices} <- Catalog.restore(source, rows) do
      {:ok, prices, Feed.validator(tag), checked_at}
    else
      _ -> :miss
    end
  rescue
    _ -> :miss
  catch
    :exit, _ -> :miss
  end

  def save(nil, _, _, _, _), do: :ok

  def save({adapter, context}, source, prices, tag, checked_at) do
    rows = for {{provider, id, kind}, rates} <- prices, do: [provider, id, kind, rates]
    value = JSON.encode!(%{prices: rows, etag: tag})
    adapter.put(context, key(source), format(source), value, checked_at, :public)
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp key(source), do: "model_prices:" <> Atom.to_string(source)

  # Language snapshots from before schedules cannot reuse their flat rates or ETags.
  defp format(:models_dev), do: 2
  defp format(:directory), do: 1
end

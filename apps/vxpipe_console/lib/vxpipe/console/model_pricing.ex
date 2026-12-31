defmodule Vxpipe.Console.ModelPricing do
  @moduledoc "Shared public prices for authorized Flow editor lookups."

  alias Vxpipe.Calls.ProviderVisibility
  alias Vxpipe.Console.ModelPricing.Cache

  @sources [models_dev: __MODULE__.Language, directory: __MODULE__.Speech]

  def pollers do
    for {source, name} <- @sources, do: {Cache, name: name, source: source}
  end

  def snapshot do
    providers =
      for {_, name} <- @sources,
          {{provider, id, capability}, rates} <- Cache.cached(name),
          reduce: %{} do
        acc ->
          path = [
            Access.key(provider, %{}),
            Access.key(:models, %{}),
            Access.key(id, %{}),
            capability
          ]

          put_in(acc, path, rates)
      end

    %{
      schema_version: 1,
      currency: "USD",
      providers: Map.drop(providers, ProviderVisibility.hidden_ids())
    }
  end
end

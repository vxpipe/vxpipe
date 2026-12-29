defmodule Vxpipe.Persistence.LanguageCatalogWorker do
  @moduledoc "Refreshes public speech language metadata using the named platform catalog binding."
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 4,
    unique: [period: :infinity, states: :incomplete]

  alias Vxpipe.CallEngine.Speech.LanguageFeed
  alias Vxpipe.Calls.ProviderCredentials
  alias Vxpipe.Persistence.{ProviderCatalogStore, Repo}

  def enqueue(provider), do: Oban.insert(Vxpipe.Persistence.Jobs, new(%{provider: provider}))

  @impl true
  def perform(%{args: %{"provider" => provider}}) do
    with {:ok, bodies} <- LanguageFeed.fetch_pages(provider, &credential/1) do
      store(Repo, provider, bodies)
    else
      {:error, :provider_credential_not_found} -> save(Repo, provider, %{})
      {:error, :voice_catalog_rate_limited} -> {:snooze, 300}
      _ -> {:error, :language_catalog_unavailable}
    end
  end

  defp credential(provider) do
    name = Application.get_env(:vxpipe_persistence, :catalog_credential_name, "catalog")

    with {:ok, resolved} <- ProviderCredentials.resolve(:platform, provider, name),
         do: {:ok, resolved.payload}
  end

  def live(provider, kind), do: LanguageFeed.fetch(provider, kind, &credential/1)

  def store(repo, provider, bodies) do
    with {:ok, normalized} <- LanguageFeed.normalize(provider, bodies),
         do: save(repo, provider, normalized)
  end

  defp save(repo, provider, data),
    do:
      ProviderCatalogStore.put(
        repo,
        "languages:" <> provider,
        1,
        JSON.encode!(data),
        DateTime.utc_now()
      )
end

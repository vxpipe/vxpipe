defmodule Vxpipe.Calls.ProviderVisibility do
  @moduledoc "Installation-level provider visibility for discovery and setup."

  @morse_ids ["morse_code", "morse_code_api"]

  def hidden_ids, do: hidden_ids(Vxpipe.Identity.DiagnosticsSettings.morse_provider_enabled?())

  @doc false
  def hidden_ids(true), do: []
  def hidden_ids(false), do: @morse_ids

  def discover(provider) when provider in @morse_ids do
    if provider in hidden_ids(), do: {:error, :unsupported_provider}, else: :ok
  end

  def discover(_provider), do: :ok

  def filter(entries, id, hidden), do: Enum.reject(entries, &(id.(&1) in hidden))

  def bindings(entries, hidden \\ hidden_ids()), do: filter(entries, & &1.provider, hidden)

  def directory(directory, catalog, hidden) do
    directory
    |> Map.update!(:bindings, &bindings(&1, hidden))
    |> Map.put(:model_catalog, model_catalog(catalog, hidden))
  end

  def model_catalog(catalog, hidden) do
    Map.new(catalog, fn {capability, providers} -> {capability, Map.drop(providers, hidden)} end)
  end
end

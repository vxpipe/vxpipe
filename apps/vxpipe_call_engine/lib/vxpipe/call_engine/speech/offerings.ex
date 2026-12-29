defmodule Vxpipe.CallEngine.Speech.Offerings do
  @moduledoc """
  Public speech keys and declaration checks shared by the speech capabilities.

  Only the fixed registry supplies installed adapters. Trusted adapters pass
  their declarations and capability-specific resolver to build/4. The resulting
  list keeps the display order, independent of which entry is recommended.
  """
  alias Vxpipe.CallEngine.Speech.Descriptor
  alias Vxpipe.Providers.Registry

  @capabilities [:stt, :tts, :sts]
  @identity [:id, :model, :variant, :upstream, :default]
  @fields Enum.sort([:settings | @identity])
  @unsupported {:error, :unsupported_capability}
  @invalid {:error, :invalid_offering}

  def resolve(capability, provider, id) do
    with {:ok, catalog} <- installed(capability, provider),
         do: fetch(catalog, capability, provider, id)
  end

  # Saved selections may contain an explicit wire name. Discovery and public
  # catalog lookup remain exact. Never guess between overlapping declarations.
  def for_selection(:tts, provider, id) do
    with {:ok, catalog} <- installed(:tts, provider),
         [offer] <- Enum.filter(catalog, &Vxpipe.CallEngine.Speech.Offering.matches_id?(&1, id)) do
      {:ok, offer}
    else
      _ -> @unsupported
    end
  end

  def for_selection(kind, provider, id), do: resolve(kind, provider, id)

  def installed(capability, provider) when capability in @capabilities and is_binary(provider) do
    with {:ok, adapter} <- Registry.resolve_capability(provider, capability),
         true <- function_exported?(adapter, :offerings, 0),
         {:ok, [_ | _] = catalog} <- adapter.offerings(),
         true <-
           Enum.all?(
             catalog,
             &(&1.capability == capability and Atom.to_string(&1.provider) == provider)
           ) do
      {:ok, catalog}
    else
      _ -> @unsupported
    end
  end

  def installed(_, _), do: @unsupported

  def fetch(catalog, capability, provider, id) do
    key = {capability, provider, id}

    case Enum.find(catalog, &same_key?({&1.capability, Atom.to_string(&1.provider), &1.id}, key)) do
      nil -> @unsupported
      offer -> {:ok, offer}
    end
  end

  @doc false
  def same_key?(declared, requested), do: declared === requested

  @doc false
  def build(capability, provider, entries, resolve) do
    with true <-
           capability in @capabilities and is_atom(provider) and Descriptor.valid_label?(provider),
         true <- is_list(entries) and Enum.all?(entries, &entry?/1),
         true <- Enum.count(entries, & &1.default) == 1,
         true <- Enum.uniq_by(entries, & &1.id) == entries do
      collect(entries, capability, provider, resolve, [])
    else
      _ -> @invalid
    end
  end

  defp collect([], _, _, _, acc), do: {:ok, Enum.reverse(acc)}

  defp collect([entry | rest], kind, host, resolve, acc) do
    with {:ok, %{capability: ^kind, provider: ^host} = offer} <- resolve.(entry),
         true <- Map.take(offer, @identity) === Map.take(entry, @identity) do
      collect(rest, kind, host, resolve, [offer | acc])
    else
      _ -> @invalid
    end
  end

  defp entry?(entry) do
    is_map(entry) and Enum.sort(Map.keys(entry)) == @fields and
      is_binary(entry.id) and Descriptor.valid_model?(entry.id) and is_boolean(entry.default) and
      is_binary(entry.upstream) and String.valid?(entry.upstream) and
      String.trim(entry.upstream) != ""
  end
end

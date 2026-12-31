defmodule Vxpipe.CallEngine.Speech.Offerings do
  @moduledoc """
  Public speech keys and declaration checks shared by the speech capabilities.

  Only the fixed registry supplies installed adapters. Trusted adapters pass
  their declarations and capability-specific resolver to build/4. The resulting
  list keeps the display order, independent of which entry is recommended.
  """
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{Descriptor, Offering, STTOffering}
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

  @doc "Read the exact installed descriptor without accepting saved aliases or fetching remote metadata."
  def public_model(capability, provider, id) do
    with {:ok, offer} <- resolve(capability, provider, id), do: {:ok, public_model(offer)}
  end

  @doc false
  def public_model(%STTOffering{} = offer), do: STTOffering.public_model(offer)
  def public_model(%Offering{} = offer), do: offer.rules.__struct__.public_model(offer)

  # Resolve the selected session once, including any saved language-dependent
  # spelling. Only an installed stream adapter can translate a recognizer ID.
  def select(%CapabilitySelection{kind: :speech_to_text} = selection) do
    recognizer(selection.provider, selection.model, CapabilitySelection.languages(selection))
  end

  def select(%CapabilitySelection{kind: kind} = selection)
      when kind in [:text_to_speech, :speech_to_speech] do
    capability = if kind == :text_to_speech, do: :tts, else: :sts

    with {:ok, offer} <- for_selection(capability, selection.provider, selection.model),
         do: {:ok, offer.session, offer, []}
  end

  def select(_selection), do: @unsupported

  @doc false
  def recognizer(provider, model, languages) do
    with {:ok, adapter, catalog} <- catalog(:stt, provider, :selection),
         {id, hints} <- recognition_id(adapter, model, languages),
         {:ok, offer} <- fetch(catalog, :stt, provider, id) do
      case offer do
        %Offering{session: implementation} -> {:ok, implementation, offer, hints}
        %STTOffering{} -> {:ok, adapter, offer, hints}
      end
    else
      _ -> @unsupported
    end
  end

  @doc false
  def recognition_id(adapter, model, languages) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :selection, 2),
      do: adapter.selection(model, languages),
      else: {model, languages}
  end

  def for_selection(:stt, provider, model) do
    with {:ok, _, offer, _} <- recognizer(provider, model, []), do: {:ok, offer}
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

  # A provider may expose a session to explicit saved selections only. Keep
  # ordinary discovery and the recommended model independent of these sessions.
  def for_selection(:sts, provider, id) do
    with {:ok, _, catalog} <- catalog(:sts, provider, :selection),
         do: fetch(catalog, :sts, provider, id)
  end

  def for_selection(kind, provider, id), do: resolve(kind, provider, id)

  def installed(capability, provider) do
    with {:ok, _, catalog} <- catalog(capability, provider, :public), do: {:ok, catalog}
  end

  defp catalog(capability, provider, scope)
       when capability in @capabilities and is_binary(provider) do
    with {:ok, adapter} <- Registry.resolve_capability(provider, capability),
         true <- function_exported?(adapter, :offerings, 0),
         {:ok, [_ | _] = public} <- adapter.offerings(),
         {:ok, extra} when is_list(extra) <- extra_sessions(adapter, scope),
         catalog = public ++ extra,
         true <- Enum.uniq_by(catalog, & &1.id) == catalog,
         true <-
           Enum.all?(
             catalog,
             &(&1.capability == capability and Atom.to_string(&1.provider) == provider)
           ) do
      {:ok, adapter, catalog}
    else
      _ -> @unsupported
    end
  end

  defp catalog(_, _, _), do: @unsupported

  defp extra_sessions(adapter, :selection) do
    if function_exported?(adapter, :selection_only, 0),
      do: adapter.selection_only(),
      else: {:ok, []}
  end

  defp extra_sessions(_, _), do: {:ok, []}

  def fetch(catalog, capability, provider, id) do
    key = {capability, provider, id}

    case Enum.filter(
           catalog,
           &same_key?({&1.capability, Atom.to_string(&1.provider), &1.id}, key)
         ) do
      [offer] -> {:ok, offer}
      _ -> @unsupported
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

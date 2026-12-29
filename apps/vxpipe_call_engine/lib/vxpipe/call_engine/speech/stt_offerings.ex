defmodule Vxpipe.CallEngine.Speech.STTOfferings do
  @moduledoc """
  Validates declarations supplied by a trusted STT adapter. Only installed/1
  looks up providers. Callers cannot select a module through a Flow.
  """
  alias Vxpipe.CallEngine.Speech.{Descriptor, LocalBinding, Offering, Offerings, STTOffering}

  @settings [:protocol, :encodings, :controls, :max_hints, :vad]
  @host [:provider, :protocols, :encodings, :controls, :max_hints, :vad]
  @invalid {:error, :invalid_offering}

  def installed(provider), do: Offerings.installed(:stt, provider)

  # A caller can start a supervised session directly, outside Flow admission.
  # Check the resolved offering again before preparing the local detector.
  def conversation(adapter, descriptor, vad) do
    with :ok <- Descriptor.validate_conversational_stt(descriptor),
         true <- supports_vad?(adapter, descriptor, vad) do
      {:ok,
       %{
         descriptor
         | settings: Map.put(descriptor.settings, :vad, vad),
           finite_input?: false,
           frame_input?: true,
           turn_finalize?: false,
           speech_start_evidence: if(vad, do: :local_acoustic, else: :transcript)
       }
       |> local_endpointing(vad)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp local_endpointing(descriptor, false), do: descriptor

  defp local_endpointing(descriptor, true),
    do: %{descriptor | endpointing: :local_gap, eager_end?: false, resume?: false}

  # Only a locally timed conversation needs the native protocol's drain window.
  def final_wait(adapter, %{settings: %{vad: true}} = descriptor) do
    with {:ok, %Offering{protocol: protocol}} <- selected(adapter, descriptor),
         %{final_wait_ms: ms} when is_integer(ms) <- protocol.speech_protocol() do
      [final_wait_ms: ms]
    else
      _ -> []
    end
  end

  def final_wait(_adapter, _descriptor), do: []

  defp selected(adapter, descriptor) do
    identity = descriptor.usage_identity

    with true <- function_exported?(adapter, :offerings, 0),
         {:ok, catalog} <- adapter.offerings() do
      if is_atom(identity.model) do
        LocalBinding.fetch(catalog, descriptor)
      else
        fetch(catalog, :stt, Atom.to_string(identity.provider), identity.model)
      end
    end
  end

  defp supports_vad?(_adapter, _descriptor, false), do: true

  defp supports_vad?(adapter, descriptor, true) do
    if function_exported?(adapter, :offerings, 0) do
      case selected(adapter, descriptor) do
        {:ok, offer} -> permits_vad?(offer, descriptor)
        _ -> false
      end
    else
      true
    end
  end

  defp permits_vad?(%Offering{} = offer, _descriptor),
    do: offer.rules.vad and offer.rules.__struct__.admitted?(offer)

  defp permits_vad?(%STTOffering{} = offer, descriptor),
    do: permitted_vad?(offer.vad, offer.protocol.features().boundary, descriptor.turn_finalize?)

  def new(host, defaults, entries) do
    with true <- fields?(host, @host),
         true <- valid_settings?(defaults),
         true <- Enum.sort(Keyword.keys(defaults)) == Enum.sort(@settings),
         true <- valid_limits?(host, Map.new(defaults)) do
      Offerings.build(:stt, host.provider, entries, &resolve(&1, host, defaults))
    else
      _ -> @invalid
    end
  end

  def fetch(catalog, :stt, provider, id), do: Offerings.fetch(catalog, :stt, provider, id)
  def fetch(_, _, _, _), do: {:error, :unsupported_capability}

  def models(catalog), do: Enum.map(catalog, &STTOffering.public_model/1)

  defp resolve(entry, host, defaults) do
    with true <- valid_entry?(entry),
         %{name: name, max_hints: max_hints} <- entry.model.variant(entry.variant),
         settings = Map.new(Keyword.merge(defaults, entry.settings)),
         true <- valid_limits?(host, settings),
         true <- subset?(settings.encodings, entry.model.encodings()),
         true <- subset?(settings.controls, entry.model.controls()),
         true <- within?(settings.max_hints, max_hints) do
      fields =
        entry
        |> Map.delete(:settings)
        |> Map.merge(settings)
        |> Map.merge(%{provider: host.provider, name: name})

      {:ok, struct!(STTOffering, fields)}
    else
      _ -> @invalid
    end
  end

  defp valid_entry?(entry) do
    implements?(entry.model, variant: 1, languages: 1, encodings: 0, controls: 0) and
      valid_settings?(entry.settings)
  end

  defp valid_settings?(settings) do
    Keyword.keyword?(settings) and Enum.uniq(Keyword.keys(settings)) == Keyword.keys(settings) and
      Enum.all?(settings, fn {key, value} -> key in @settings and not is_nil(value) end)
  end

  defp valid_limits?(host, settings) do
    is_list(host.protocols) and settings.protocol in host.protocols and
      implements?(
        settings.protocol,
        Vxpipe.CallEngine.Speech.STTProtocol.behaviour_info(:callbacks)
      ) and
      settings.encodings != [] and subset?(settings.encodings, host.encodings) and
      subset?(settings.controls, host.controls) and within?(settings.max_hints, host.max_hints) and
      is_boolean(settings.vad) and is_boolean(host.vad) and (host.vad or not settings.vad) and
      supported?(settings.protocol.features(), settings)
  end

  defp supported?(
         %{
           encodings: encodings,
           controls: controls,
           max_hints: max,
           boundary: boundary,
           readiness: readiness,
           endpointing: endpointing
         },
         settings
       ) do
    readiness in [:provider_acknowledged, :initialized] and
      endpointing in [:provider_semantic, :provider_gap] and
      subset?(settings.encodings, encodings) and subset?(settings.controls, controls) and
      within?(settings.max_hints, max) and
      safe_vad?(settings.vad, boundary, :force_end_turn in settings.controls)
  end

  defp supported?(_, _), do: false

  @doc false
  def permitted_vad?(allowed, boundary, finalize?),
    do: allowed and safe_vad?(true, boundary, finalize?)

  def safe_vad?(false, _, _), do: true
  def safe_vad?(true, :independent_segments, _), do: true
  def safe_vad?(true, :forced, true), do: true
  def safe_vad?(_, _, _), do: false

  defp fields?(map, fields), do: is_map(map) and Enum.sort(Map.keys(map)) == Enum.sort(fields)

  defp implements?(module, functions) do
    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?(functions, fn {name, arity} -> function_exported?(module, name, arity) end)
  end

  defp subset?(values, allowed) do
    is_list(values) and is_list(allowed) and Enum.uniq(values) == values and
      Enum.all?(values, &(&1 in allowed))
  end

  defp within?(:all, :all), do: true

  defp within?(value, max) when is_integer(value) and value >= 0,
    do: max == :all or (is_integer(max) and value <= max)

  defp within?(_, _), do: false
end

defmodule Vxpipe.CallEngine.Speech.Offering do
  @moduledoc """
  A trusted model variant bound to a provider's native session protocol.
  Only the provider declaration can supply modules, limits or a wire spelling.
  """
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    LocalBinding,
    Offering,
    Offerings,
    Recognition,
    Synthesis,
    TwoWay
  }

  @enforce_keys [
    :capability,
    :provider,
    :id,
    :model,
    :variant,
    :upstream,
    :default,
    :protocol,
    :session,
    :rules
  ]
  defstruct @enforce_keys ++ [:encoding]

  @invalid {:error, :invalid_offering}
  @unsupported {:error, :unsupported_capability}
  @contracts %{stt: Recognition, tts: Synthesis, sts: TwoWay}

  def entry(id, model, variant, default, settings \\ []) do
    %{id: id, model: model, variant: variant, default: default, upstream: id, settings: settings}
  end

  def direct(kind, provider, protocol, entries) do
    host = %{capability: kind, provider: provider, protocols: [protocol], limits: []}
    new(host, [protocol: protocol], entries)
  end

  def new(
        %{capability: kind, provider: provider, protocols: protocols, limits: limits} = host,
        defaults,
        entries
      )
      when map_size(host) == 4 do
    with {:ok, contract} <- Map.fetch(@contracts, kind),
         true <- is_list(protocols) and protocols != [] and Enum.uniq(protocols) == protocols,
         true <- Enum.all?(protocols, &protocol?(&1, contract)),
         true <- keywords?(limits) and keywords?(defaults),
         true <- Keyword.get(defaults, :protocol) in protocols,
         true <- default_encoding?(defaults) do
      Offerings.build(kind, provider, entries, &bind(&1, contract, host, defaults))
    else
      _ -> @invalid
    end
  end

  def new(_, _, _), do: @invalid

  defp protocol?(module, contract) do
    implements?(module, speech_protocol: 0, new: 1, settings: 1) and
      contract.protocol?(module.speech_protocol())
  end

  # Encodings are closed protocol settings, independent of the model limits.
  # Check the host default even if every entry overrides it.
  defp default_encoding?(defaults) do
    not Keyword.has_key?(defaults, :encoding) or encoding?(defaults[:protocol], defaults)
  end

  defp encoding?(protocol, options) do
    if function_exported?(protocol, :valid_encoding?, 1),
      do: protocol.valid_encoding?(options[:encoding]) == true,
      else: not Keyword.has_key?(options, :encoding)
  end

  defp bind(entry, contract, host, defaults) do
    with true <- implements?(entry.model, variant: 1) and keywords?(entry.settings),
         rules when is_struct(rules, contract) <- entry.model.variant(entry.variant),
         {:ok, allowed} <- contract.narrow(rules, host.limits, entry),
         {:ok, _} <-
           contract.narrow(allowed, Keyword.drop(defaults, [:protocol, :encoding]), entry),
         {protocol, overrides} <- Keyword.pop(Keyword.merge(defaults, entry.settings), :protocol),
         true <- protocol in host.protocols,
         true <- encoding?(protocol, overrides),
         {encoding, overrides} = Keyword.pop(overrides, :encoding),
         profile = protocol.speech_protocol(),
         {:ok, effective} <- contract.narrow(allowed, overrides, entry),
         true <- contract.compatible?(effective, profile),
         offer =
           resolved(
             Map.put(entry, :encoding, encoding),
             host,
             protocol,
             profile.session,
             effective
           ),
         true <- LocalBinding.admitted?(offer, profile),
         true <- contract.admitted?(offer) do
      {:ok, offer}
    else
      _ -> @invalid
    end
  end

  defp resolved(entry, host, protocol, session, effective) do
    fields =
      entry
      |> Map.delete(:settings)
      |> Map.merge(%{
        provider: host.provider,
        capability: host.capability,
        protocol: protocol,
        session: session,
        rules: effective
      })

    struct!(Offering, fields)
  end

  def models(adapter) do
    {:ok, catalog} = adapter.offerings()
    Enum.map(catalog, & &1.rules.__struct__.public_model(&1))
  end

  def for_options(adapter, options, default) do
    with true <- keywords?(options),
         {:ok, entries} <- adapter.offerings(),
         id = Keyword.get(options, :model, default),
         %Offering{} = offer <- Enum.find(entries, &(&1.id == id)) do
      {:ok, offer}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def upstream(adapter, id) do
    {:ok, offer} = for_options(adapter, [model: id], nil)
    offer.upstream
  end

  def matches_id?(%{id: id}, id), do: true
  def matches_id?(%{capability: :tts} = offer, id), do: Synthesis.wire_model?(offer, id)
  def matches_id?(_, _), do: false

  def selection_options(offer, %CapabilitySelection{provider_options: specific} = selection)
      when specific == %{} do
    kind = offer.rules.__struct__

    if selection.provider == Atom.to_string(offer.provider) and
         matches_id?(offer, selection.model) and
         selection.kind == kind.selection_kind() and
         LocalBinding.accepts?(offer, selection.credential_name) do
      kind.selection_options(offer, selection)
    else
      @unsupported
    end
  end

  def selection_options(_, _), do: @unsupported
  def languages(offer), do: offer.rules.__struct__.languages(offer.rules)
  def hints(offer, preferences), do: offer.rules.__struct__.hints(offer.rules, preferences || [])

  def hints(%Offering{capability: :tts} = offer, preferences, options),
    do: Synthesis.hints(offer.rules, preferences || [], options)

  def normalize(input, allowed) when is_map(input) do
    Enum.reduce_while(input, {:ok, []}, fn {key, value}, {:ok, acc} ->
      case Enum.find(allowed, &(Atom.to_string(&1) == key)) do
        nil -> {:halt, {:error, :unsupported_capability}}
        key -> {:cont, {:ok, [{key, value} | acc]}}
      end
    end)
  end

  def normalize(_input, _allowed), do: {:error, :unsupported_capability}

  @doc false
  def wire?(session, wire) do
    implements?(session, wire_contract: 0) and implements?(wire, session.wire_contract())
  end

  @doc false
  def session?(module, behaviour) do
    required =
      behaviour.behaviour_info(:callbacks) -- behaviour.behaviour_info(:optional_callbacks)

    implements?(module, required) and function_exported?(module, :__info__, 1) and
      behaviour in List.flatten(Keyword.get_values(module.__info__(:attributes), :behaviour))
  end

  @doc false
  def implements?(module, functions) do
    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?(functions, fn {name, arity} -> function_exported?(module, name, arity) end)
  end

  @doc false
  def keywords?(options),
    do: Keyword.keyword?(options) and Enum.uniq_by(options, &elem(&1, 0)) == options

  @doc false
  def valid_rates?([_ | _] = rates), do: distinct_rates?(rates, [])
  def valid_rates?(_), do: false

  defp distinct_rates?([], _seen), do: true

  defp distinct_rates?([rate | rest], seen) when is_integer(rate) and rate > 0,
    do: rate not in seen and distinct_rates?(rest, [rate | seen])

  defp distinct_rates?(_, _), do: false

  @doc false
  def subset?(values, allowed),
    do:
      is_list(values) and is_list(allowed) and Enum.uniq(values) == values and
        Enum.all?(values, &(&1 in allowed))
end

defmodule Vxpipe.CallEngine.Speech.Offering do
  @moduledoc """
  A trusted model variant bound to a provider's native session protocol.
  Only the provider declaration can supply modules, limits or a wire spelling.
  """
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{Offering, Offerings, Recognition}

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
  defstruct @enforce_keys

  @invalid {:error, :invalid_offering}
  @unsupported {:error, :unsupported_capability}
  @contracts %{stt: Recognition}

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
         true <- Keyword.get(defaults, :protocol) in protocols do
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

  defp bind(entry, contract, host, defaults) do
    with true <- implements?(entry.model, variant: 1) and keywords?(entry.settings),
         rules when is_struct(rules, contract) <- entry.model.variant(entry.variant),
         {:ok, allowed} <- contract.narrow(rules, host.limits),
         {:ok, _} <- contract.narrow(allowed, Keyword.delete(defaults, :protocol)),
         {protocol, overrides} <- Keyword.pop(Keyword.merge(defaults, entry.settings), :protocol),
         true <- protocol in host.protocols,
         profile = protocol.speech_protocol(),
         {:ok, effective} <- contract.narrow(allowed, overrides),
         true <- contract.compatible?(effective, profile),
         offer = resolved(entry, host, protocol, profile.session, effective),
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

  def selection_options(offer, %CapabilitySelection{provider_options: specific} = selection)
      when specific == %{} do
    kind = offer.rules.__struct__

    if selection.provider == Atom.to_string(offer.provider) and selection.model == offer.id and
         selection.kind == kind.selection_kind() do
      kind.selection_options(offer, selection)
    else
      @unsupported
    end
  end

  def selection_options(_, _), do: @unsupported
  def languages(offer), do: offer.rules.__struct__.languages(offer.rules)
  def hints(offer, preferences), do: offer.rules.__struct__.hints(offer.rules, preferences || [])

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
  def subset?(values, allowed),
    do: is_list(values) and Enum.uniq(values) == values and Enum.all?(values, &(&1 in allowed))
end

defmodule Vxpipe.CallEngine.Speech.NativeBinding do
  @moduledoc """
  Private proof of a prepared native session. Two tenants can share identical
  credentials, so each preparation also stamps its configuration with a fresh
  reference. This proof never goes into a Flow or a public descriptor.
  """
  alias Vxpipe.CallEngine.{CredentialSource, ProviderCredential, SpeechRuntimeOptions}
  alias Vxpipe.CallEngine.Speech.{Offering, Synthesis}

  @derive {Inspect, only: [:tenant]}
  @enforce_keys [:offer, :tenant, :credential, :config, :descriptor, :transport]
  defstruct @enforce_keys ++ [phase: :ready]
  @invalid {:error, :invalid_configuration}

  def resolve(offer, selection, tenant, options) do
    protocol = offer.protocol
    kind = selection.kind

    with {:ok, public} <- Offering.selection_options(offer, selection),
         {:ok, descriptor} <- describe(offer, public),
         {:ok, settings} <- SpeechRuntimeOptions.resolve(Keyword.get(options, kind), offer, kind),
         {:ok, %ProviderCredential{} = credential} <-
           CredentialSource.resolve(tenant, selection, options),
         {:ok, auth} <- authenticate(protocol.speech_protocol().auth, credential),
         {:ok, %^protocol{} = config} <- protocol.new(auth ++ public),
         {:ok, ^descriptor} <- describe(offer, protocol.settings(config)) do
      bind(offer, tenant, credential, config, descriptor, settings)
    else
      _ -> @invalid
    end
  end

  defp describe(offer, public) do
    with {:ok, descriptor} <- offer.session.configure(public),
         true <- descriptor.kind == offer.capability,
         true <- descriptor.usage_identity.provider == offer.provider,
         true <- descriptor.usage_identity.model == usage_model(offer, public) do
      {:ok, descriptor}
    else
      _ -> @invalid
    end
  end

  defp usage_model(%Offering{capability: :tts} = offer, public),
    do: Synthesis.usage_model(offer, public[:model])

  defp usage_model(offer, _), do: offer.id

  defp authenticate(:origin, %{auth_kind: "api_key", payload: %{"base_url" => origin} = payload})
       when is_binary(origin) do
    case Map.fetch(payload, "api_key") do
      {:ok, key} when is_binary(key) -> {:ok, [base_url: origin, api_key: key]}
      :error -> {:ok, [base_url: origin]}
      _ -> @invalid
    end
  end

  defp authenticate(:origin, %{payload: %{"base_url" => _}}), do: @invalid
  defp authenticate(:origin, credential), do: authenticate(:api_key, credential)

  defp authenticate(:optional_region, %{payload: %{"region" => _}} = credential),
    do: authenticate(:regional, credential)

  defp authenticate(:optional_region, credential), do: authenticate(:api_key, credential)

  defp authenticate(:regional, %{
         auth_kind: "api_key",
         payload: %{"api_key" => key, "region" => region}
       }),
       do: {:ok, [api_key: key, region: region]}

  defp authenticate(:api_key, %{auth_kind: "api_key", payload: %{"api_key" => key}})
       when is_binary(key) and byte_size(key) > 0,
       do: {:ok, [api_key: key]}

  defp authenticate(_, _), do: @invalid

  defp bind(offer, tenant, credential, config, descriptor, settings) do
    config = Map.replace!(config, :speech_ref, make_ref())

    identity =
      ProviderCredential.binding_identity(credential) |> Map.put("version", credential.version)

    proof = %__MODULE__{
      offer: offer,
      phase: if(offer.capability == :sts, do: :pending, else: :ready),
      tenant: tenant,
      credential:
        Map.merge(identity, %{"name" => credential.name, "provider" => credential.provider}),
      descriptor: descriptor,
      transport: selected_transport(settings),
      config: config
    }

    settings =
      settings
      |> Keyword.put(:credential_identity, identity)
      |> Keyword.put(:speech_binding, proof)

    {:ok, {offer.session, config}, settings}
  end

  # The private prompt and tools are resolved after the provider credential.
  # Authenticate the original, unmodified selection before attaching them.
  def pending(session, config, settings) do
    with true <- Offering.keywords?(settings),
         [] <- Keyword.keys(settings) -- [:speech_binding, :credential_identity],
         %__MODULE__{phase: :pending, config: ^config, transport: transport} = proof <-
           settings[:speech_binding],
         true <- transport == %{} and is_reference(config.speech_ref),
         {:ok, offer, public} <- public(:sts, session, config),
         true <- prepared?(settings, offer),
         {:ok, descriptor} <- describe(offer, public),
         true <- bound?(proof.descriptor, descriptor) do
      {:ok, proof}
    else
      _ -> @invalid
    end
  end

  def runtime(capability, session, config, settings) when capability in [:stt, :tts] do
    with true <- Offering.keywords?(settings),
         {:ok, offer, public} <- public(capability, session, config),
         {:ok, descriptor} <- describe(offer, public),
         true <- prepared?(settings, offer),
         {:ok, private} <- transport(offer, settings),
         private = [config: config] ++ Keyword.take(settings, [:speech_binding]) ++ private,
         true <- authorized?(session, descriptor, private) do
      {:ok, {session, public}, private, descriptor}
    else
      _ -> @invalid
    end
  end

  def runtime(_, _, _, _), do: @invalid

  def public(capability, session, %protocol{model: id} = config) do
    with true <- Code.ensure_loaded?(session) and function_exported?(session, :offerings, 0),
         {:ok, catalog} <- session.offerings(),
         [%Offering{} = offer] <-
           Enum.filter(
             catalog,
             &(&1.capability == capability and &1.session == session and &1.protocol == protocol and
                 Offering.matches_id?(&1, id))
           ) do
      {:ok, offer, protocol.settings(config)}
    else
      _ -> @invalid
    end
  end

  def public(_, _, _), do: @invalid

  defp prepared?(settings, offer) do
    identity = Keyword.get(settings, :credential_identity)

    case Keyword.get(settings, :speech_binding) do
      %__MODULE__{offer: ^offer, credential: credential} ->
        bound?(identity, Map.drop(credential, ["provider", "name"]))

      nil ->
        is_nil(identity)

      _ ->
        false
    end
  end

  defp selected_transport(options),
    do:
      options
      |> Keyword.take([:wire_module, :wire_options, :activity_options, :request_module])
      |> Map.new()

  defp transport(%Offering{capability: :tts} = offer, settings) do
    options =
      Keyword.drop(settings, [:enabled, :maximum_requests, :speech_binding, :credential_identity])

    Synthesis.transport(offer, options)
  end

  defp transport(offer, settings) do
    with false <- Keyword.has_key?(settings, :request_module),
         {:wire, default} <- offer.protocol.speech_protocol().transport,
         nil <- Keyword.get(settings, :transport),
         nil <- Keyword.get(settings, :transport_options),
         module when is_atom(module) and not is_nil(module) <-
           Keyword.get(settings, :wire_module, default),
         true <- Offering.wire?(offer.session, module),
         options = Keyword.get(settings, :wire_options, []),
         true <- Keyword.keyword?(options),
         {:ok, activity} <- activity_options(offer.protocol.speech_protocol(), settings) do
      {:ok, [wire_module: module, wire_options: options] ++ activity}
    else
      _ -> @invalid
    end
  end

  defp activity_options(%{activity_options: true}, settings) do
    value = Keyword.get(settings, :activity_options, [])
    if Keyword.keyword?(value), do: {:ok, [activity_options: value]}, else: @invalid
  end

  defp activity_options(_, settings) do
    if Keyword.has_key?(settings, :activity_options), do: @invalid, else: {:ok, []}
  end

  @doc false
  def bound?(expected, actual), do: expected === actual

  @doc false
  def startable?(kind, :ready) when kind in [:stt, :tts, :sts], do: true
  def startable?(_, _), do: false

  # A two-way session has only its activation and exact private transport.
  # Reject every added key, including options unknown to the selected protocol.
  defp session_transport(:sts, private),
    do: private |> Keyword.drop([:speech_binding, :config]) |> Map.new()

  defp session_transport(_, private), do: selected_transport(private)

  def authorized?(session, descriptor, private) do
    config = Keyword.get(private, :config)

    case Keyword.get(private, :speech_binding) do
      %__MODULE__{} = proof ->
        Offering.keywords?(private) and startable?(proof.offer.capability, proof.phase) and
          bound?(
            {proof.offer.session, proof.descriptor, proof.config, proof.transport},
            {session, descriptor, config, session_transport(proof.offer.capability, private)}
          ) and
          is_reference(config.speech_ref)

      nil ->
        not match?(%{speech_ref: ref} when not is_nil(ref), config)

      _ ->
        false
    end
  end
end

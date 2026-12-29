defmodule Vxpipe.CallEngine.Speech.STTBinding do
  @moduledoc """
  Private result of resolving the selected tenant, credential and offering.
  An allocation checks this independently retained expectation before dialing.
  Recovery retains the credential snapshot. Session.start supplies a fresh generation.
  """
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{Offerings, STTOffering, STTOfferings}
  alias Vxpipe.CallEngine.{CredentialSource, ProviderCredential, SpeechRuntimeOptions}

  @derive {Inspect, only: [:adapter]}
  @enforce_keys [:adapter, :tenant, :credential, :offer, :config]
  defstruct @enforce_keys

  # Native sessions can also declare offerings. Only a stream adapter
  # implements this binding and its normalized event protocol.
  def stream?(adapter) do
    Code.ensure_loaded?(adapter) and function_exported?(adapter, :offerings, 0) and
      match?({:ok, [%STTOffering{} | _]}, adapter.offerings())
  end

  # The caller supplies the adapter from the fixed registry. Offline conformance
  # tests supply their own adapter at this boundary, never through a Flow.
  def resolve(adapter, %CapabilitySelection{kind: :speech_to_text} = selection, tenant, options) do
    with {:ok, offers} <- adapter.offerings(),
         {id, hints} <-
           Offerings.recognition_id(
             adapter,
             selection.model,
             CapabilitySelection.languages(selection)
           ),
         {:ok, offer} <- STTOfferings.fetch(offers, :stt, selection.provider, id),
         {:ok, public} <-
           STTOffering.selection_options(offer, selection, hints),
         {:ok, settings} <-
           SpeechRuntimeOptions.resolve(
             Keyword.get(options, :speech_to_text),
             adapter,
             :speech_to_text
           ),
         {:ok, %ProviderCredential{} = credential} <-
           CredentialSource.resolve(tenant, selection, options),
         {:ok, config} <- adapter.prepare(public, credential),
         true <- Map.new(adapter.public_options(config)) == Map.new(public) do
      # Two tenants may share a platform key. Even byte-identical credentials
      # from different resolutions cannot be exchanged.
      config = Map.replace!(config, :binding, make_ref())

      identity =
        ProviderCredential.binding_identity(credential)
        |> Map.merge(%{
          "version" => credential.version,
          "name" => credential.name,
          "provider" => credential.provider
        })

      binding = %__MODULE__{
        adapter: adapter,
        tenant: tenant,
        credential: identity,
        offer: offer,
        config: config
      }

      credential_identity = Map.drop(identity, ["name", "provider"])

      settings =
        settings
        |> Keyword.put(:credential_identity, credential_identity)
        |> Keyword.put(:stt_binding, binding)

      {:ok, {adapter, config}, settings}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def shared?(private) do
    inner = Keyword.get(private, :recognizer_private, private)
    match?(%__MODULE__{}, Keyword.get(inner, :stt_binding))
  end

  def recognizer_private(private, vad) do
    inner = Keyword.get(private, :recognizer_private, [])
    if shared?(inner), do: Keyword.put(inner, :local_endpointing, vad), else: inner
  end

  def runtime(adapter, config, settings) do
    binding = Keyword.get(settings, :stt_binding)

    with nil <- Keyword.get(settings, :transport),
         nil <- Keyword.get(settings, :transport_options),
         module when is_atom(module) <- Keyword.get(settings, :wire_module, adapter.wire_module()),
         opts when is_list(opts) <- Keyword.get(settings, :wire_options, []),
         true <- Keyword.keyword?(opts),
         true <- matches?(binding, adapter, config) do
      private = [config: config, wire_module: module, wire_options: opts, stt_binding: binding]
      {:ok, {adapter, adapter.public_options(config)}, private}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def authorize(adapter, descriptor, private) do
    config = Keyword.fetch!(private, :config)
    binding = Keyword.get(private, :stt_binding)

    with true <- matches?(binding, adapter, config),
         {:ok, offers} <- adapter.offerings(),
         {:ok, offer} <-
           STTOfferings.fetch(
             offers,
             :stt,
             Atom.to_string(descriptor.usage_identity.provider),
             descriptor.usage_identity.model
           ),
         true <- is_nil(binding) or binding.offer == offer,
         {:ok, ^descriptor} <- STTOffering.configure(offer, adapter.public_options(config)) do
      {:ok, offer}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  @doc false
  def bound?(expected_adapter, expected_config, adapter, config),
    do: expected_adapter === adapter and expected_config === config

  defp matches?(%__MODULE__{} = binding, adapter, config),
    do: bound?(binding.adapter, binding.config, adapter, config)

  defp matches?(nil, adapter, config), do: adapter.standalone?(config)
  defp matches?(_, _, _), do: false
end

defmodule Vxpipe.CallEngine.Speech.LocalBinding do
  @moduledoc """
  A credential-free protocol is pinned to one local implementation. A hosted
  protocol cannot inherit its permission to run without credentials.
  """
  alias Vxpipe.CallEngine.{CredentialSource, SpeechRuntimeOptions}
  alias Vxpipe.CallEngine.Speech.Offering

  @enforce_keys [:key, :usage_model, :implementation]
  defstruct @enforce_keys

  @invalid {:error, :invalid_configuration}

  @doc false
  def permits?(declared, selected, credential),
    do: declared === selected and is_nil(credential)

  defp key(offer), do: {offer.provider, offer.id, offer.model, offer.variant}

  def admitted?(offer, %{auth: %__MODULE__{} = local, transport: :local}),
    do:
      permits?(local.key, key(offer), nil) and offer.id == offer.upstream and
        Vxpipe.CallEngine.Speech.Descriptor.valid_model?(local.usage_model) and
        Offering.implements?(local.implementation, configure: 1)

  def admitted?(_, %{auth: %__MODULE__{}}), do: false
  def admitted?(_, %{transport: :local}), do: false
  def admitted?(_, _), do: true

  def accepts?(offer, credential) do
    case offer.protocol.speech_protocol().auth do
      %__MODULE__{} = local -> permits?(local.key, key(offer), credential)
      _ -> true
    end
  end

  def adapter?(%{session: provider}, provider), do: true

  def adapter?(offer, provider),
    do: match?(%__MODULE__{implementation: ^provider}, offer.protocol.speech_protocol().auth)

  def usage_model(offer) do
    case offer.protocol.speech_protocol().auth do
      %__MODULE__{usage_model: model} -> model
      _ -> offer.id
    end
  end

  def resolve(offer, selection, tenant, options) do
    kind = selection.kind

    with %{auth: %__MODULE__{} = local, transport: :local} <- offer.protocol.speech_protocol(),
         {:ok, public} <- Offering.selection_options(offer, selection),
         {:ok, settings} <- SpeechRuntimeOptions.resolve(Keyword.get(options, kind), offer, kind),
         {:ok, nil} <- CredentialSource.resolve(tenant, selection, options),
         {:ok, descriptor} <- offer.session.configure(public),
         true <- descriptor.kind == offer.capability,
         true <- descriptor.usage_identity.provider == offer.provider,
         true <- descriptor.usage_identity.model == local.usage_model do
      {:ok, {offer.session, public}, settings}
    else
      _ -> @invalid
    end
  end

  # Local descriptors retain their original atom labels. Require an unambiguous
  # mapping to a declaration before starting a local session or a detector.
  def fetch(catalog, descriptor) do
    identity = descriptor.usage_identity

    matches =
      Enum.filter(catalog, fn offer ->
        is_struct(offer, Offering) and offer.capability == descriptor.kind and
          offer.provider == identity.provider and usage_model(offer) == identity.model and
          offer.protocol.speech_protocol().transport == :local
      end)

    case matches do
      [one] -> {:ok, one}
      _ -> @invalid
    end
  end

  def runtime(kind, {provider, options} = selected, settings) do
    with true <- Offering.keywords?(settings) and runtime_options?(kind, settings),
         true <- Offering.implements?(provider, offerings: 0, configure: 1),
         {:ok, catalog} <- provider.offerings(),
         {:ok, %{kind: ^kind} = descriptor} <- provider.configure(options),
         {:ok, offer} <- fetch(catalog, descriptor),
         true <- adapter?(offer, provider) do
      {:ok, selected, [], descriptor}
    else
      _ -> @invalid
    end
  end

  defp runtime_options?(:stt, settings), do: Keyword.keys(settings) -- [:media_ingress] == []

  defp runtime_options?(:sts, settings), do: settings == []

  defp runtime_options?(:tts, settings) do
    limit = Keyword.get(settings, :maximum_requests, 1)
    Keyword.keys(settings) -- [:maximum_requests] == [] and is_integer(limit) and limit > 0
  end
end

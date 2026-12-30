defmodule Vxpipe.CallEngine.Speech.LocalBinding do
  @moduledoc """
  A credential-free protocol is pinned to one local implementation. A hosted
  protocol cannot inherit its permission to run without credentials.
  """
  alias Vxpipe.CallEngine.SpeechRuntimeOptions
  alias Vxpipe.CallEngine.Speech.{Descriptor, Offering}

  @enforce_keys [:key, :usage_model, :implementation]
  defstruct @enforce_keys ++ [usage_provider: nil]

  @invalid {:error, :invalid_configuration}

  @doc false
  def permits?(declared, selected, credential),
    do: declared === selected and is_nil(credential)

  defp key(offer), do: {offer.provider, offer.id, offer.model, offer.variant}

  def admitted?(offer, %{auth: %__MODULE__{} = local, transport: :local}),
    do:
      permits?(local.key, key(offer), nil) and offer.id == offer.upstream and
        Descriptor.valid_model?(local.usage_model) and
        (is_nil(local.usage_provider) or
           (offer.capability == :sts and Descriptor.valid_label?(local.usage_provider))) and
        Offering.implements?(local.implementation, configure: 1)

  def admitted?(_, %{auth: %__MODULE__{}}), do: false
  def admitted?(_, %{transport: :local}), do: false
  def admitted?(_, _), do: true

  # Hosted protocols may pass admission too. Only an admitted local binding
  # pins an implementation that does not need a credential.
  def local?(%Offering{} = offer) do
    protocol = offer.protocol.speech_protocol()
    credential_free?(protocol.transport, admitted?(offer, protocol))
  end

  def local?(_), do: false

  @doc false
  def credential_free?(transport, admitted?), do: transport == :local and admitted?

  def accepts?(offer, credential) do
    case offer.protocol.speech_protocol().auth do
      %__MODULE__{} = local -> permits?(local.key, key(offer), credential)
      _ -> true
    end
  end

  def adapter?(%{session: provider}, provider), do: true

  def adapter?(offer, provider),
    do: match?(%__MODULE__{implementation: ^provider}, offer.protocol.speech_protocol().auth)

  # A local test session may have a previously recorded provider label of its own.
  def usage_provider(offer) do
    case offer.protocol.speech_protocol().auth do
      %__MODULE__{usage_provider: label} when not is_nil(label) -> label
      _ -> offer.provider
    end
  end

  def usage_model(offer) do
    case offer.protocol.speech_protocol().auth do
      %__MODULE__{usage_model: model} -> model
      _ -> offer.id
    end
  end

  # The exact local key and a nil credential are checked by selection_options/2.
  # A local declaration never needs a tenant credential lookup.
  def resolve(offer, selection, options) do
    kind = selection.kind

    with %{auth: %__MODULE__{} = local, transport: :local} <- offer.protocol.speech_protocol(),
         {:ok, public} <- Offering.selection_options(offer, selection),
         {:ok, settings} <- SpeechRuntimeOptions.resolve(Keyword.get(options, kind), offer, kind),
         {:ok, descriptor} <- offer.session.configure(public),
         true <- descriptor.kind == offer.capability,
         true <- descriptor.usage_identity.provider == usage_provider(offer),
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
          usage_provider(offer) == identity.provider and usage_model(offer) == identity.model and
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

defmodule Vxpipe.CallEngine.Speech.ClipRecognition do
  @moduledoc """
  Validates a recognizer for a finite recording of played speech.

  Buffered input is an explicit protocol guarantee. A conversational endpoint
  or a transport with a finish callback alone cannot establish that guarantee.
  The installed adapter must still accept the exact saved selection.
  """
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.SpeechToTextRuntime

  alias Vxpipe.CallEngine.Speech.{
    Descriptor,
    LocalBinding,
    NativeBinding,
    Offering,
    Offerings,
    Recognition,
    STTOffering,
    STTProvider
  }

  @enforce_keys [:provider, :private, :descriptor]
  @derive {Inspect, only: []}
  defstruct @enforce_keys ++ [permit: nil, streaming?: false, stream_module: nil]

  @invalid {:error, :unsupported_clip_recognition}

  @doc "Require one source at speech readiness, without starting an idle recognition session."
  def ready?(true, nil, _, _), do: true

  def ready?(
        false,
        %__MODULE__{
          descriptor: %{kind: :stt, finite_input?: true, format: %{sample_rate: rate}}
        },
        rate,
        true
      ),
      do: true

  def ready?(_, _, _, _), do: false

  def eligible?(offer, adapter) do
    Offering.session?(adapter, STTProvider) and
      Offering.implements?(adapter, offerings: 0, finish_input: 1) and
      declared?(offer, adapter) and (buffered?(offer, adapter) or streaming?(offer))
  end

  def streaming?(%Offering{capability: :stt, rules: %Recognition{controls: controls}} = offer) do
    :finite_input in controls and
      offer.id in Map.get(offer.protocol.speech_protocol(), :streaming_agent_models, [])
  end

  def streaming?(_), do: false

  defp declared?(%{provider: provider, id: id} = offer, adapter)
       when is_atom(provider) and is_binary(id) do
    with {:ok, offers} <- adapter.offerings(),
         {:ok, ^offer} <- Offerings.fetch(offers, :stt, Atom.to_string(provider), id) do
      true
    else
      _ -> false
    end
  end

  defp declared?(_, _), do: false

  defp buffered?(
         %Offering{capability: :stt, session: adapter, rules: %Recognition{} = rules} = offer,
         adapter
       ) do
    profile = offer.protocol.speech_protocol()
    permits?(profile[:buffered_input?], :finite_input in rules.controls, true)
  end

  defp buffered?(%STTOffering{capability: :stt} = offer, _) do
    features = offer.protocol.features()

    permits?(
      features[:buffered_input?],
      :finite_input in offer.controls,
      :linear16 in offer.encodings
    )
  end

  defp buffered?(_, _), do: false

  @doc false
  def permits?(buffered, finite, pcm), do: buffered == true and finite and pcm

  def describe(selection, %{provider: provider, model: id}) do
    with {:ok, speech} <- Offerings.for_selection(:sts, provider, id),
         {:ok, _, offer, _} <- Offerings.select(selection),
         true <-
           streaming?(offer) or
             not Map.get(
               Offerings.public_model(speech),
               :requires_streaming_agent_transcription,
               false
             ) do
      describe(selection)
    else
      _ -> @invalid
    end
  end

  @doc "Check the selected public configuration before resolving any credentials."
  def describe(%CapabilitySelection{kind: :speech_to_text, vad: false} = selection) do
    with :ok <- CapabilitySelection.validate(selection, []),
         {:ok, adapter, offer, hints} <- Offerings.select(selection),
         true <- eligible?(offer, adapter),
         {:ok, options} <- options(offer, selection, hints),
         {:ok, %Descriptor{finite_input?: true, kind: :stt} = descriptor} <-
           adapter.configure(options),
         :ok <- Descriptor.validate(descriptor),
         true <- pcm?(descriptor.format) and matches?(offer, options, descriptor) do
      {:ok, descriptor}
    else
      _ -> @invalid
    end
  end

  def describe(_), do: @invalid

  def bind(
        %CapabilitySelection{kind: :speech_to_text, vad: false} = selection,
        {adapter, _} = resolved,
        settings,
        format
      ) do
    with :ok <- CapabilitySelection.validate(selection, []),
         {:ok, ^adapter, offer, hints} <- Offerings.select(selection),
         {:ok, expected} <- options(offer, selection, hints),
         {:ok, {^adapter, public} = provider, private} <-
           SpeechToTextRuntime.provider(resolved, settings),
         true <- Offering.keywords?(public) and Map.new(public) == Map.new(expected) do
      configure(offer, provider, private, format)
    else
      _ -> @invalid
    end
  end

  def bind(_, _, _, _), do: @invalid

  defp options(%STTOffering{} = offer, selection, hints),
    do: STTOffering.selection_options(offer, selection, hints)

  defp options(%Offering{} = offer, selection, _),
    do: Offering.selection_options(offer, selection)

  # Conformance tests can exercise a trusted adapter without installing it.
  @doc false
  def configure(offer, {adapter, options} = provider, private, format) do
    with true <-
           eligible?(offer, adapter) and Offering.keywords?(private) and
             Offering.keywords?(options),
         {:ok, %Descriptor{finite_input?: true, kind: :stt, format: ^format} = descriptor} <-
           adapter.configure(options),
         :ok <- Descriptor.validate(descriptor),
         true <- pcm?(format) and matches?(offer, options, descriptor) do
      {:ok,
       %__MODULE__{
         provider: provider,
         private: private,
         descriptor: descriptor,
         streaming?: streaming?(offer),
         stream_module: stream_module(offer)
       }}
    else
      _ -> @invalid
    end
  end

  defp stream_module(offer) do
    if streaming?(offer) do
      offer.protocol.speech_protocol() |> Map.get(:agent_streams, %{}) |> Map.get(offer.id)
    end
  end

  def warm(%__MODULE__{stream_module: module, provider: {adapter, _}} = binding)
      when not is_nil(module) do
    if NativeBinding.authorized?(adapter, binding.descriptor, binding.private) do
      module.warm(binding.private)
    end
  end

  def warm(_binding), do: :ok

  def revoke(%__MODULE__{stream_module: module, private: private}) when not is_nil(module),
    do: module.revoke(private)

  def revoke(_binding), do: :ok

  defp matches?(%STTOffering{} = offer, options, descriptor),
    do: STTOffering.configure(offer, options) == {:ok, descriptor}

  defp matches?(%Offering{} = offer, _, descriptor) do
    descriptor.usage_identity.provider == LocalBinding.usage_provider(offer) and
      descriptor.usage_identity.model == LocalBinding.usage_model(offer) and
      descriptor.format.sample_rate in offer.rules.sample_rates
  end

  defp pcm?(%{
         encoding: :linear16,
         container: :raw,
         channels: 1,
         signed?: true,
         byte_order: :little,
         sample_rate: rate
       }),
       do: rate in 1..48_000

  defp pcm?(_), do: false
end

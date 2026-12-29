defmodule Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution do
  @moduledoc "Resolves pinned speech selections into privately authenticated provider configuration."

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{LocalBinding, NativeBinding, Offering, Offerings, STTBinding}
  alias Vxpipe.CallEngine.CapabilityCatalog

  def resolve_provider(nil, _tenant_id, _options, _kind), do: {:ok, nil}

  def resolve_provider(
        %CapabilitySelection{} = selection,
        tenant_id,
        options,
        kind
      ) do
    with true <- selection.kind == kind,
         {:ok, provider} <- target(selection),
         {:ok, _, _} = resolved <- resolve_adapter(provider, selection, tenant_id, options, kind) do
      resolved
    else
      _unsupported -> {:error, unsupported_speech_configuration_reason(kind)}
    end
  rescue
    _exception -> {:error, unsupported_speech_configuration_reason(kind)}
  end

  # Planning must validate runtime overrides against the same variant as preparation.
  def target(selection) do
    with {:ok, provider} <- CapabilityCatalog.adapter(selection) do
      target(provider, selection, selection.kind)
    end
  end

  defp target(provider, selection, :speech_to_text) do
    if STTBinding.stream?(provider),
      do: {:ok, provider},
      else: offering(:stt, provider, selection)
  end

  defp target(provider, selection, :text_to_speech),
    do: offering(:tts, provider, selection)

  defp target(provider, selection, :speech_to_speech),
    do: offering(:sts, provider, selection)

  defp target(_, _, _), do: {:error, :unsupported_capability}

  defp offering(capability, provider, selection) do
    case Offerings.for_selection(capability, selection.provider, selection.model) do
      {:ok, %Offering{session: ^provider}} = result -> result
      _ -> {:error, :unsupported_capability}
    end
  end

  defp resolve_adapter(%Offering{} = offer, selection, tenant, options, _kind) do
    case offer.protocol.speech_protocol().transport do
      :local -> LocalBinding.resolve(offer, selection, tenant, options)
      _ -> NativeBinding.resolve(offer, selection, tenant, options)
    end
  end

  defp resolve_adapter(provider, selection, tenant, options, :speech_to_text),
    do: STTBinding.resolve(provider, selection, tenant, options)

  def usage_provider(tenant, selection, {:ok, identity}) do
    identity
    |> Keyword.put(:integration_id, CapabilitySelection.identity(selection, tenant))
    |> Vxpipe.CallEngine.Usage.ProviderContext.new()
  end

  def usage_provider(_tenant, _selection, _unavailable), do: {:error, :invalid_usage_identity}

  def unsupported_speech_configuration_reason(:speech_to_text),
    do: :unsupported_speech_to_text_configuration

  def unsupported_speech_configuration_reason(:speech_to_speech),
    do: :unsupported_speech_to_speech_configuration

  def unsupported_speech_configuration_reason(:text_to_speech),
    do: :unsupported_text_to_speech_configuration
end

defmodule Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution do
  @moduledoc "Resolves pinned speech selections into privately authenticated provider configuration."

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{LocalBinding, NativeBinding, Offering, Offerings, STTBinding}
  alias Vxpipe.CallEngine.{CapabilityCatalog, CredentialSource, SpeechRuntimeOptions}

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

  defp target(provider, selection, :text_to_speech) do
    if Offering.implements?(provider, offerings: 0),
      do: offering(:tts, provider, selection),
      else: {:ok, provider}
  end

  defp target(provider, _, _), do: {:ok, provider}

  defp offering(capability, provider, selection) do
    case Offerings.resolve(capability, selection.provider, selection.model) do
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

  defp resolve_adapter(provider, selection, tenant_id, options, kind),
    do: resolve_native(provider, selection, tenant_id, options, kind)

  defp resolve_native(provider, selection, tenant_id, options, kind) do
    with {:ok, settings} <-
           SpeechRuntimeOptions.resolve(Keyword.get(options, kind), provider, kind),
         {:ok, credential} <- CredentialSource.resolve(tenant_id, selection, options),
         {:ok, selected_options} <- CapabilityCatalog.speech_options(selection),
         {:ok, selected_options} <- authenticate_speech(selected_options, credential),
         true <- Code.ensure_loaded?(provider),
         {:ok, provider_config} <- configure_provider(provider, selected_options, kind) do
      settings =
        if credential do
          identity =
            credential
            |> Vxpipe.CallEngine.ProviderCredential.binding_identity()
            |> Map.put("version", credential.version)

          Keyword.put(settings, :credential_identity, identity)
        else
          settings
        end

      {:ok, {provider, provider_config}, settings}
    end
  end

  def usage_provider(tenant, selection, {:ok, identity}) do
    identity
    |> Keyword.put(:integration_id, CapabilitySelection.identity(selection, tenant))
    |> Vxpipe.CallEngine.Usage.ProviderContext.new()
  end

  def usage_provider(_tenant, _selection, _unavailable), do: {:error, :invalid_usage_identity}

  defp configure_provider(
         Vxpipe.Providers.Deepgram.TTSSession,
         options,
         :text_to_speech
       ),
       do: Vxpipe.Providers.Deepgram.FluxTextToSpeech.new(options)

  defp configure_provider(Vxpipe.Providers.Rime.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.Rime.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.Soniox.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.Soniox.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.Inworld.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.Inworld.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.Sarvam.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.Sarvam.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.AssemblyAI.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.AssemblyAI.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.Mistral.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.Mistral.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.MiniMax.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.MiniMax.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.Cartesia.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.Cartesia.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.FishAudio.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.FishAudio.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.ElevenLabs.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.ElevenLabs.TTS.new(options)

  defp configure_provider(Vxpipe.Providers.MorseCode.Remote.TTSSession, options, :text_to_speech),
    do: Vxpipe.Providers.MorseCode.Remote.TTS.new(options)

  defp configure_provider(provider, options, :text_to_speech) do
    case provider.configure(options) do
      {:ok, _descriptor} -> {:ok, options}
      {:error, _reason} = error -> error
    end
  end

  defp configure_provider(provider, options, :speech_to_speech) do
    Vxpipe.CallEngine.SpeechToSpeechRuntime.configure(provider, options)
  end

  defp configure_provider(provider, options, _kind),
    do: configure_provider_struct(provider, options)

  defp configure_provider_struct(provider, options) do
    if function_exported?(provider, :new, 1),
      do: provider.new(options),
      else: {:error, :invalid_configuration}
  end

  defp authenticate_speech(options, nil), do: {:ok, options}

  defp authenticate_speech(options, %Vxpipe.CallEngine.ProviderCredential{
         provider: "morse_code_api",
         payload: %{"base_url" => origin, "api_key" => key}
       })
       when is_binary(origin) and is_binary(key),
       do: {:ok, [base_url: origin, api_key: key] ++ options}

  defp authenticate_speech(options, %Vxpipe.CallEngine.ProviderCredential{
         provider: "morse_code_api",
         payload: %{"base_url" => origin}
       })
       when is_binary(origin),
       do: {:ok, [base_url: origin] ++ options}

  defp authenticate_speech(options, %Vxpipe.CallEngine.ProviderCredential{
         provider: provider,
         auth_kind: "api_key",
         payload: %{"api_key" => key, "region" => region}
       })
       when provider in ["soniox", "assemblyai", "minimax"],
       do: {:ok, [api_key: key, region: region] ++ options}

  defp authenticate_speech(options, %Vxpipe.CallEngine.ProviderCredential{
         auth_kind: "api_key",
         payload: %{"api_key" => api_key}
       }),
       do: {:ok, Keyword.put(options, :api_key, api_key)}

  defp authenticate_speech(_options, _credential), do: {:error, :unsupported_provider_auth}

  def unsupported_speech_configuration_reason(:speech_to_text),
    do: :unsupported_speech_to_text_configuration

  def unsupported_speech_configuration_reason(:speech_to_speech),
    do: :unsupported_speech_to_speech_configuration

  def unsupported_speech_configuration_reason(:text_to_speech),
    do: :unsupported_text_to_speech_configuration
end

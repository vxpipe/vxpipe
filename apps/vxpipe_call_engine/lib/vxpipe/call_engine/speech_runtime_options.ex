defmodule Vxpipe.CallEngine.SpeechRuntimeOptions do
  @moduledoc "Internal speech transport defaults and explicit per-call test overrides."

  alias Vxpipe.CallEngine.Speech.ContextTTSSocket
  alias Vxpipe.CallEngine.Speech.{LocalBinding, RequestTTSProvider, STTBinding}
  alias Vxpipe.Providers.MorseCode.DuplexSTSSession
  alias Vxpipe.Providers.Deepgram
  alias Vxpipe.Providers.Google.STSSession, as: GoogleSTSSession
  alias Vxpipe.CallEngine.Speech.Offering
  alias Vxpipe.Providers.Inworld.TTSSession, as: InworldTTSSession
  alias Vxpipe.Providers.Sarvam.TTSSession, as: SarvamTTSSession
  alias Vxpipe.Providers.AssemblyAI.TTSSession, as: AssemblyAITTSSession
  alias Vxpipe.Providers.Soniox.TTSSession, as: SonioxTTSSession
  alias Vxpipe.Providers.Mistral.TTSSession, as: MistralTTSSession

  alias Vxpipe.Providers.MiniMax.TTSSession, as: MiniMaxTTSSession
  alias Vxpipe.Providers.Cartesia.TTSSession, as: CartesiaTTSSession
  alias Vxpipe.Providers.FishAudio.TTSSession, as: FishAudioTTSSession
  alias Vxpipe.Providers.ElevenLabs.TTSSession, as: ElevenLabsTTSSession
  alias Vxpipe.Providers.ElevenLabs.RealtimeSession
  alias Vxpipe.Providers.MorseCode.Remote.TTSSession, as: RemoteMorseTTSSession
  alias Vxpipe.Providers.OpenAI.GPTLiveSession
  alias Vxpipe.Providers.Rime.TTSSession

  @media_ingress [
    maximum_frames: 50,
    maximum_bytes: 262_144,
    maximum_age_ms: 2_000,
    maximum_consecutive_overflows: 5
  ]

  def resolve(nil, provider, kind), do: resolve([], provider, kind)

  def resolve(overrides, provider, kind) when is_list(overrides) do
    with {:ok, overrides} <- Keyword.validate(overrides, providers: %{}),
         providers when is_map(providers) <- Keyword.fetch!(overrides, :providers),
         settings when is_list(settings) <- Map.get(providers, adapter(provider), []),
         true <- Keyword.keyword?(settings) do
      # Retired enablement flags in old test overrides have no authority.
      settings = settings |> Keyword.delete(:enabled) |> defaults(kind)
      validate_options(provider, kind, settings)
    else
      _invalid -> {:error, :invalid_speech_runtime_options}
    end
  end

  def resolve(_overrides, _provider, _kind), do: {:error, :invalid_speech_runtime_options}

  defp adapter(%Offering{session: session}), do: session
  defp adapter(provider), do: provider

  defp defaults(settings, :speech_to_text),
    do: Keyword.put_new(settings, :media_ingress, @media_ingress)

  defp defaults(settings, :text_to_speech),
    do:
      Keyword.put_new(
        settings,
        :maximum_requests,
        Vxpipe.CallEngine.Capability.TextToSpeech.default_maximum_requests()
      )

  defp defaults(settings, _kind), do: settings

  defp validate_options(%Offering{capability: :stt} = offer, :speech_to_text, settings) do
    case offer.protocol.speech_protocol() do
      %{transport: :local} -> Keyword.validate(settings, media_ingress: nil)
      protocol -> recognition_wire(offer, protocol, settings)
    end
  end

  defp validate_options(%Offering{capability: :tts} = offer, :text_to_speech, settings) do
    with true <- Offering.keywords?(settings),
         count when is_integer(count) and count > 0 <- Keyword.get(settings, :maximum_requests),
         {:ok, transport} <-
           RequestTTSProvider.transport(offer, Keyword.delete(settings, :maximum_requests)) do
      {:ok, [maximum_requests: count] ++ transport}
    else
      _ -> {:error, :invalid_speech_runtime_options}
    end
  end

  defp validate_options(AssemblyAITTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        wire_module: Vxpipe.Providers.AssemblyAI.TTSSocket,
        wire_options: []
      )

  defp validate_options(SarvamTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        request_module: Vxpipe.Providers.Sarvam.TTSRequest
      )

  defp validate_options(Deepgram.TTSSession, :text_to_speech, settings) do
    Keyword.validate(settings,
      maximum_requests: nil,
      wire_module: Deepgram.TTSSocket,
      wire_options: []
    )
  end

  defp validate_options(TTSSession, :text_to_speech, settings),
    do: Keyword.validate(settings, maximum_requests: nil)

  defp validate_options(MiniMaxTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        request_module: Vxpipe.Providers.MiniMax.TTSRequest
      )

  defp validate_options(FishAudioTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        request_module: Vxpipe.Providers.FishAudio.TTSRequest
      )

  defp validate_options(provider, :text_to_speech, settings)
       when provider in [CartesiaTTSSession, SonioxTTSSession, InworldTTSSession],
       do:
         Keyword.validate(settings,
           maximum_requests: nil,
           wire_module: ContextTTSSocket,
           wire_options: []
         )

  defp validate_options(MistralTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        wire_module: Vxpipe.Providers.Mistral.TTSSocket,
        wire_options: []
      )

  defp validate_options(ElevenLabsTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        wire_module: ContextTTSSocket,
        wire_options: []
      )

  defp validate_options(RemoteMorseTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        wire_module: ContextTTSSocket,
        wire_options: []
      )

  defp validate_options(
         Vxpipe.CallEngine.Provider.MorseCodeTTS.Session,
         :text_to_speech,
         settings
       ),
       do: Keyword.validate(settings, maximum_requests: nil)

  defp validate_options(
         Vxpipe.Providers.MorseCode.TTSSession,
         :text_to_speech,
         settings
       ),
       do: Keyword.validate(settings, maximum_requests: nil)

  defp validate_options(
         Vxpipe.Providers.MorseCode.STSSession,
         :speech_to_speech,
         settings
       ),
       do: Keyword.validate(settings, [])

  defp validate_options(DuplexSTSSession, :speech_to_speech, settings),
    do: Keyword.validate(settings, [])

  defp validate_options(GPTLiveSession, :speech_to_speech, settings),
    do: Keyword.validate(settings, [])

  defp validate_options(GoogleSTSSession, :speech_to_speech, settings),
    do: Keyword.validate(settings, [])

  defp validate_options(adapter, :speech_to_speech, settings)
       when adapter in [
              RealtimeSession,
              Vxpipe.Providers.Google.DuplexSession,
              Vxpipe.Providers.FishAudio.RealtimeSession,
              Vxpipe.Providers.FishAudio.LiveSession
            ],
       do: Keyword.validate(settings, [])

  defp validate_options(provider, :speech_to_text, settings) when is_atom(provider) do
    if STTBinding.stream?(provider) do
      Keyword.validate(settings,
        media_ingress: nil,
        wire_module: provider.wire_module(),
        wire_options: []
      )
    else
      default_options(provider, :speech_to_text, settings)
    end
  end

  defp validate_options(provider, :text_to_speech, settings) when is_atom(provider),
    do: default_options(provider, :text_to_speech, settings)

  defp validate_options(_provider, _kind, _settings),
    do: {:error, :invalid_speech_runtime_options}

  defp default_options(provider, kind, settings) do
    with true <- Offering.implements?(provider, offerings: 0),
         {:ok, catalog} <- provider.offerings(),
         %Offering{} = offer <-
           Enum.find(catalog, &default?(&1, kind, provider)) do
      validate_options(offer, kind, settings)
    else
      _ -> {:error, :invalid_speech_runtime_options}
    end
  end

  defp default?(%Offering{default: true} = offer, kind, provider),
    do: offer.rules.__struct__.selection_kind() == kind and LocalBinding.adapter?(offer, provider)

  defp default?(_, _, _), do: false

  defp recognition_wire(offer, protocol, settings) do
    extras = if Map.get(protocol, :activity_options, false), do: [activity_options: []], else: []

    with {:wire, wire} <- protocol.transport,
         true <- Offering.keywords?(settings),
         {:ok, resolved} <-
           Keyword.validate(
             settings,
             [media_ingress: nil, wire_module: wire, wire_options: []] ++ extras
           ),
         true <- Keyword.keyword?(Keyword.get(resolved, :activity_options, [])),
         true <- Offering.wire?(offer.session, resolved[:wire_module]),
         true <- Keyword.keyword?(resolved[:wire_options]) do
      {:ok, resolved}
    else
      _ -> {:error, :invalid_speech_runtime_options}
    end
  end
end

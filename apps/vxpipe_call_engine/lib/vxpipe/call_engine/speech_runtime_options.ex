defmodule Vxpipe.CallEngine.SpeechRuntimeOptions do
  @moduledoc "Internal speech transport defaults and explicit per-call test overrides."

  alias Vxpipe.CallEngine.Speech.ContextTTSSocket
  alias Vxpipe.CallEngine.Speech.STTBinding
  alias Vxpipe.Providers.MorseCode.DuplexSTSSession
  alias Vxpipe.Providers.Deepgram
  alias Vxpipe.Providers.Google.STTSession, as: GoogleSTTSession
  alias Vxpipe.Providers.Google.TTSSession, as: GoogleTTSSession
  alias Vxpipe.Providers.Zenmux.TTSSession, as: ZenmuxTTSSession
  alias Vxpipe.Providers.Google.STSSession, as: GoogleSTSSession
  alias Vxpipe.CallEngine.Speech.Offering
  alias Vxpipe.Providers.Inworld.STTSession, as: InworldSTTSession
  alias Vxpipe.Providers.Inworld.TTSSession, as: InworldTTSSession
  alias Vxpipe.Providers.Sarvam.STTSession, as: SarvamSTTSession
  alias Vxpipe.Providers.Sarvam.TTSSession, as: SarvamTTSSession
  alias Vxpipe.Providers.AssemblyAI.STTSession, as: AssemblyAISTTSession
  alias Vxpipe.Providers.AssemblyAI.TTSSession, as: AssemblyAITTSSession
  alias Vxpipe.Providers.Cartesia.STTSession, as: CartesiaSTTSession
  alias Vxpipe.Providers.Soniox.TTSSession, as: SonioxTTSSession
  alias Vxpipe.Providers.Mistral.STTSession, as: MistralSTTSession
  alias Vxpipe.Providers.Mistral.TTSSession, as: MistralTTSSession

  alias Vxpipe.Providers.MiniMax.TTSSession, as: MiniMaxTTSSession
  alias Vxpipe.Providers.FishAudio.STTSession, as: FishAudioSTTSession
  alias Vxpipe.Providers.Cartesia.TTSSession, as: CartesiaTTSSession
  alias Vxpipe.Providers.FishAudio.TTSSession, as: FishAudioTTSSession
  alias Vxpipe.Providers.ElevenLabs.TTSSession, as: ElevenLabsTTSSession
  alias Vxpipe.Providers.ElevenLabs.{STTSession, RealtimeSession}
  alias Vxpipe.Providers.MorseCodeApi.STTSession, as: MorseCodeApiSTTSession
  alias Vxpipe.Providers.MorseCodeApi.TTSSession, as: MorseCodeApiTTSSession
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
    with {:wire, wire} <- offer.protocol.speech_protocol().transport,
         true <- Offering.keywords?(settings),
         {:ok, resolved} <-
           Keyword.validate(settings, media_ingress: nil, wire_module: wire, wire_options: []),
         true <- Offering.wire?(offer.session, resolved[:wire_module]),
         true <- Keyword.keyword?(resolved[:wire_options]) do
      {:ok, resolved}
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

  defp validate_options(AssemblyAISTTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.AssemblyAI.STTSocket,
      wire_options: []
    )
  end

  defp validate_options(SarvamTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        request_module: Vxpipe.Providers.Sarvam.TTSRequest
      )

  defp validate_options(SarvamSTTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.Sarvam.STTSocket,
      wire_options: []
    )
  end

  defp validate_options(InworldSTTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.Inworld.STTSocket,
      wire_options: []
    )
  end

  defp validate_options(GoogleSTTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.Google.STTSocket,
      wire_options: []
    )
  end

  defp validate_options(MistralSTTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.Mistral.STTSocket,
      wire_options: []
    )
  end

  defp validate_options(CartesiaSTTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.Cartesia.STTSocket,
      wire_options: []
    )
  end

  defp validate_options(FishAudioSTTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.FishAudio.STTSocket,
      wire_options: []
    )
  end

  defp validate_options(STTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.ElevenLabs.ScribeSocket,
      wire_options: [],
      activity_options: []
    )
  end

  defp validate_options(MorseCodeApiSTTSession, :speech_to_text, settings) do
    Keyword.validate(settings,
      media_ingress: nil,
      wire_module: Vxpipe.Providers.MorseCodeApi.STTSocket,
      wire_options: []
    )
  end

  defp validate_options(
         Vxpipe.CallEngine.Provider.MorseCodeSTT.Session,
         :speech_to_text,
         settings
       ),
       do: Keyword.validate(settings, media_ingress: nil)

  defp validate_options(
         Vxpipe.Providers.MorseCode.STTSession,
         :speech_to_text,
         settings
       ),
       do: Keyword.validate(settings, media_ingress: nil)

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

  defp validate_options(ZenmuxTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        request_module: Vxpipe.Providers.Zenmux.TTSRequest
      )

  defp validate_options(GoogleTTSSession, :text_to_speech, settings),
    do:
      Keyword.validate(settings,
        maximum_requests: nil,
        request_module: Vxpipe.Providers.Google.TTSRequest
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

  defp validate_options(MorseCodeApiTTSSession, :text_to_speech, settings),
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

  defp validate_options(provider, :speech_to_text, settings) do
    if STTBinding.stream?(provider) do
      Keyword.validate(settings,
        media_ingress: nil,
        wire_module: provider.wire_module(),
        wire_options: []
      )
    else
      with true <- Code.ensure_loaded?(provider) and function_exported?(provider, :offerings, 0),
           {:ok, catalog} <- provider.offerings(),
           %Offering{} = offer <- Enum.find(catalog, &(&1.session == provider and &1.default)) do
        validate_options(offer, :speech_to_text, settings)
      else
        _ -> {:error, :invalid_speech_runtime_options}
      end
    end
  end

  defp validate_options(_provider, _kind, _settings),
    do: {:error, :invalid_speech_runtime_options}
end

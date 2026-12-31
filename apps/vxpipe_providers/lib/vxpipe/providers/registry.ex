defmodule Vxpipe.Providers.Registry do
  @moduledoc "Fixed, exact provider capability catalog."

  @registrations %{
    inworld: Vxpipe.Providers.Inworld,
    sarvam: Vxpipe.Providers.Sarvam,
    assemblyai: Vxpipe.Providers.AssemblyAI,
    cartesia: Vxpipe.Providers.Cartesia,
    minimax: Vxpipe.Providers.MiniMax,
    fish_audio: Vxpipe.Providers.FishAudio,
    elevenlabs: Vxpipe.Providers.ElevenLabs,
    mistral: Vxpipe.Providers.Mistral,
    deepseek: Vxpipe.Providers.DeepSeek,
    openrouter: Vxpipe.Providers.OpenRouter,
    fireworks: Vxpipe.Providers.Fireworks,
    deepgram: Vxpipe.Providers.Deepgram,
    google: Vxpipe.Providers.Google,
    jev: Vxpipe.Providers.Jev,
    morse_code: {Vxpipe.Providers.MorseCode, :built_in},
    morse_code_api: {Vxpipe.Providers.MorseCode, :remote},
    openai: Vxpipe.Providers.OpenAI,
    rime: Vxpipe.Providers.Rime,
    soniox: Vxpipe.Providers.Soniox,
    smallest_ai: Vxpipe.Providers.SmallestAI,
    telnyx: Vxpipe.Providers.Telnyx,
    twilio: Vxpipe.Providers.Twilio,
    zenmux: Vxpipe.Providers.Zenmux
  }

  @providers Map.new(@registrations, fn {id, registration} ->
               {Atom.to_string(id), registration}
             end)

  @spec fetch(term()) :: {:ok, module()} | {:error, :unsupported_provider}
  def fetch(provider) do
    with {:ok, registration} <- registration(provider) do
      case registration do
        {manifest, _profile} -> {:ok, manifest}
        manifest -> {:ok, manifest}
      end
    end
  end

  defp registration(provider) do
    case Map.fetch(@providers, provider) do
      {:ok, manifest} -> {:ok, manifest}
      :error -> {:error, :unsupported_provider}
    end
  end

  defp capabilities({manifest, profile}), do: manifest.capabilities(profile)
  defp capabilities(manifest), do: manifest.capabilities()

  @spec fetch_capability(term(), term()) ::
          {:ok, module()} | {:error, :unsupported_provider | :unsupported_provider_capability}
  def fetch_capability(provider, capability) do
    with {:ok, registration} <- registration(provider) do
      case Map.fetch(capabilities(registration), capability) do
        {:ok, implementation} -> {:ok, implementation}
        :error -> {:error, :unsupported_provider_capability}
      end
    end
  end

  @doc "Resolves a declared capability only when its owning application is installed."
  @spec resolve_capability(term(), term()) ::
          {:ok, module()}
          | {:error,
             :unsupported_provider
             | :unsupported_provider_capability
             | :provider_implementation_unavailable}
  def resolve_capability(provider, capability) do
    with {:ok, implementation} <- fetch_capability(provider, capability) do
      if Code.ensure_loaded?(implementation),
        do: {:ok, implementation},
        else: {:error, :provider_implementation_unavailable}
    end
  end

  @spec catalog() :: %{String.t() => [Vxpipe.Providers.capability()]}
  def catalog do
    Map.new(@providers, fn {id, registration} ->
      {id, capabilities(registration) |> Map.keys() |> Enum.sort()}
    end)
  end

  @doc "Declared speech language metadata source, independent of public capability names."
  @spec language_catalog(term()) :: module() | nil
  def language_catalog(provider) do
    case registration(provider) do
      {:ok, {manifest, profile}} -> catalog_source(manifest, [profile])
      {:ok, manifest} -> catalog_source(manifest, [])
      _ -> nil
    end
  end

  defp catalog_source(manifest, arguments) do
    if Code.ensure_loaded?(manifest) and
         function_exported?(manifest, :language_catalog, length(arguments)),
       do: apply(manifest, :language_catalog, arguments)
  end

  @doc "Closed speech telemetry keys, built without loading any session implementation."
  @spec speech_labels() :: Vxpipe.Providers.SpeechLabels.index()
  def speech_labels do
    @registrations
    |> Enum.map(fn {id, registration} ->
      declared = capabilities(registration)
      {id, declared, speech_telemetry(registration)}
    end)
    |> Vxpipe.Providers.SpeechLabels.build!()
  end

  defp speech_telemetry({manifest, profile}) do
    if function_exported?(manifest, :speech_telemetry, 1),
      do: manifest.speech_telemetry(profile),
      else: %{}
  end

  defp speech_telemetry(manifest) do
    if function_exported?(manifest, :speech_telemetry, 0),
      do: manifest.speech_telemetry(),
      else: %{}
  end
end

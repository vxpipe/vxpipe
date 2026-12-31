defmodule Vxpipe.CallEngine.ModelCatalog do
  @moduledoc "Installed provider and public model listings for flow capabilities."

  alias Vxpipe.CallEngine.Speech.{CatalogLanguages, ClipRecognition, LocalBinding, Offerings}
  alias Vxpipe.Providers.Registry

  @capabilities %{
    "speech_to_text" => :stt,
    "text_to_speech" => :tts,
    "speech_to_speech" => :sts,
    "llm" => :llm,
    "decisions" => :decisions
  }
  @names %{
    "soniox" => "Soniox",
    "inworld" => "Inworld",
    "sarvam" => "Sarvam",
    "assemblyai" => "AssemblyAI",
    "minimax" => "MiniMax",
    "cartesia" => "Cartesia",
    "fish_audio" => "Fish Audio",
    "deepgram" => "Deepgram",
    "deepseek" => "DeepSeek",
    "elevenlabs" => "ElevenLabs",
    "mistral" => "Mistral",
    "fireworks" => "Fireworks",
    "google" => "Google",
    "jev" => "TypeSafe",
    "morse_code" => "MorseCode Local",
    "morse_code_api" => "MorseCode API",
    "openai" => "OpenAI",
    "openrouter" => "OpenRouter",
    "rime" => "Rime",
    "zenmux" => "ZenMux",
    "telnyx" => "Telnyx",
    "twilio" => "Twilio"
  }

  defdelegate preload_language_models(), to: Vxpipe.AgentRuntime.ModelCatalog, as: :preload

  def provider_name(id), do: Map.get(@names, id, id)

  def catalog do
    Map.new(@capabilities, fn {capability, _kind} ->
      {:ok, providers} = providers(capability)

      listings =
        Map.new(providers, fn provider ->
          {:ok, models} = models(provider.id, capability)
          {provider.id, models}
        end)

      {capability, listings}
    end)
  end

  def providers(capability) do
    with {:ok, kind} <- kind(capability) do
      providers =
        Registry.catalog()
        |> Enum.filter(fn {provider, capabilities} ->
          kind in capabilities and installed?(provider, kind)
        end)
        |> Enum.map(fn {id, _capabilities} -> %{id: id, name: provider_name(id)} end)
        |> Enum.sort_by(& &1.id)

      {:ok, providers}
    end
  end

  defp installed?(provider, kind) when kind in [:stt, :tts, :sts],
    do: match?({:ok, _, [_ | _]}, speech_catalog(provider, kind))

  defp installed?(provider, kind),
    do: match?({:ok, _}, Registry.resolve_capability(provider, kind))

  # This catalog can run with only provider manifests on the code path. Resolve
  # the installed application before calling its speech code and preserve the
  # registry's distinct unknown, unsupported and unavailable errors.
  defp speech_catalog(provider, kind) when kind in [:stt, :tts, :sts] do
    with {:ok, adapter} <- Registry.resolve_capability(provider, kind),
         {:ok, catalog} <- Offerings.installed(kind, provider),
         do: {:ok, adapter, catalog}
  end

  defp speech_catalog(_, _), do: {:error, :unsupported_capability}

  # The provider list has one availability flag per capability. Never extend a
  # local variant's exemption to a hosted sibling or a selection-only profile.
  def credential_required?(provider, capability) do
    with {:ok, kind} <- kind(capability),
         {:ok, _, [_ | _] = catalog} <- speech_catalog(provider, kind) do
      not Enum.all?(catalog, &LocalBinding.local?/1)
    else
      _ -> true
    end
  end

  def credential_required?(provider, capability, id) do
    with {:ok, kind} <- kind(capability),
         {:ok, _, catalog} <- speech_catalog(provider, kind),
         {:ok, offer} <- Offerings.fetch(catalog, kind, provider, id) do
      not LocalBinding.local?(offer)
    else
      _ -> true
    end
  end

  def models(provider, "decisions") do
    with {:ok, adapter} <- Registry.resolve_capability(provider, :decisions) do
      models =
        adapter.models()
        |> Enum.sort()
        |> Enum.with_index()
        |> Enum.map(fn {id, index} ->
          %{id: id, name: decisions_model_name(provider, id), default: index == 0, voices: nil}
        end)

      {:ok, models}
    else
      _invalid -> {:error, :unsupported_provider_capability}
    end
  end

  def models(provider, capability) do
    with {:ok, kind} <- kind(capability), do: list_models(provider, kind)
  end

  defp list_models(provider, :llm) do
    with {:ok, _} <- Registry.resolve_capability(provider, :llm),
         do: Vxpipe.AgentRuntime.ModelCatalog.models(provider)
  end

  defp list_models(provider, kind) do
    with {:ok, adapter, catalog} <- speech_catalog(provider, kind) do
      source = CatalogLanguages.source(kind, provider)

      models =
        Enum.map(catalog, fn offer ->
          offer
          |> Offerings.public_model()
          |> language_descriptor(kind, provider, source)
          |> agent_transcription(offer, adapter)
        end)

      {:ok, models}
    end
  end

  defp agent_transcription(model, %{capability: :stt} = offer, adapter) do
    eligible = ClipRecognition.eligible?(offer, adapter)
    model = Map.put(model, :supports_agent_transcription, eligible)

    if eligible and ClipRecognition.streaming?(offer),
      do: Map.put(model, :supports_streaming_agent_transcription, true),
      else: model
  end

  defp agent_transcription(model, _, _), do: model

  defp language_descriptor(model, kind, provider, source) do
    case CatalogLanguages.describe(kind, provider, model.id, source) do
      nil -> model
      descriptor -> Map.put(model, :languages, descriptor)
    end
  end

  defp decisions_model_name("openai", "gpt-6-luna"), do: "GPT-6 Luna"
  defp decisions_model_name("jev", "jev-1.14.0"), do: "Jev 1.14.0"
  defp decisions_model_name("jev", "jev-latest"), do: "Jev Latest"
  defp decisions_model_name(_provider, id), do: id

  defp kind("model_inference"), do: {:ok, :llm}

  defp kind(capability) do
    case Map.fetch(@capabilities, capability) do
      {:ok, kind} -> {:ok, kind}
      :error -> {:error, :invalid_capability}
    end
  end
end

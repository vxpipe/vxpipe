defmodule Vxpipe.CallEngine.CapabilityCatalog do
  @moduledoc "Closed mapping from inline capability selections to internal adapters."

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Offering, Offerings, STTOffering}
  alias Vxpipe.Providers.Registry

  def validate(%CapabilitySelection{
        kind: :decisions,
        provider: "fixture",
        model: "fixture",
        credential_name: nil,
        options: options,
        provider_options: specific,
        languages: [],
        vad: false
      })
      when map_size(options) == 0 and map_size(specific) == 0, do: :ok

  def validate(%CapabilitySelection{kind: :decisions} = selection) do
    case adapter(selection) do
      {:ok, _module} -> :ok
      {:error, _reason} = error -> error
    end
  end

  def validate(%CapabilitySelection{kind: :llm, provider: provider} = selection)
      when provider in [
             "google",
             "zenmux",
             "openai",
             "deepseek",
             "openrouter",
             "fireworks",
             "mistral"
           ] do
    case Vxpipe.AgentRuntime.ProviderSelection.translate(
           selection.provider,
           selection.model,
           selection.options,
           selection.provider_options
         ) do
      {:ok, _options} -> :ok
      {:error, _reason} -> {:error, :unsupported_capability}
    end
  end

  def validate(%CapabilitySelection{
        kind: :llm,
        provider: "fixture",
        credential_name: nil,
        options: options,
        provider_options: specific
      })
      when map_size(options) == 0 and map_size(specific) == 0, do: :ok

  def validate(%CapabilitySelection{provider_options: specific} = selection)
      when map_size(specific) == 0 do
    with {:ok, session, offer, hints} <- Offerings.select(selection),
         {:ok, options} <- speech_options(offer, selection, hints),
         {:ok, _descriptor} <- session.configure(options) do
      :ok
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def validate(_selection), do: {:error, :unsupported_capability}

  def adapter(%CapabilitySelection{kind: :llm, provider: provider})
      when provider in [
             "google",
             "zenmux",
             "openai",
             "deepseek",
             "openrouter",
             "fireworks",
             "mistral"
           ],
      do: {:ok, Vxpipe.AgentRuntime.Provider.ReqLLM}

  def adapter(
        %CapabilitySelection{
          kind: :decisions,
          languages: [],
          vad: false,
          options: options,
          provider_options: specific
        } = selection
      )
      when map_size(options) == 0 and map_size(specific) == 0 do
    with {:ok, module} <- Registry.resolve_capability(selection.provider, :decisions),
         true <- selection.model in module.models() do
      {:ok, module}
    else
      _invalid -> {:error, :unsupported_capability}
    end
  end

  def adapter(selection) do
    with {:ok, session, _, _} <- Offerings.select(selection), do: {:ok, session}
  end

  def credential_required?(%CapabilitySelection{kind: kind, provider: "fixture"})
      when kind in [:llm, :decisions], do: false

  def credential_required?(%CapabilitySelection{} = selection) do
    case Offerings.select(selection) do
      {:ok, _, offer, _} -> not LocalBinding.local?(offer)
      _ -> true
    end
  end

  def speech_options(%CapabilitySelection{} = selection) do
    with {:ok, _, offer, hints} <- Offerings.select(selection),
         do: speech_options(offer, selection, hints)
  end

  def speech_options(_selection), do: {:error, :unsupported_capability}

  defp speech_options(%Offering{} = offer, selection, _hints),
    do: Offering.selection_options(offer, selection)

  defp speech_options(%STTOffering{} = offer, selection, hints),
    do: STTOffering.selection_options(offer, selection, hints)
end

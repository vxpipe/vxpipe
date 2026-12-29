defmodule Vxpipe.CallEngine.SpeechToSpeechRuntime do
  @moduledoc "Resolved agent speech-to-speech provider with private credential material."

  alias Vxpipe.CallEngine.Usage.ProviderContext
  alias Vxpipe.CallEngine.PlanStartup.SpeechToSpeechActivation
  alias Vxpipe.CallEngine.Speech.{Descriptor, Offering, TwoWay}
  alias Vxpipe.CallEngine.Speech.TwoWay.Runtime

  @derive {Inspect, only: [:call_id, :participant_id, :activation_id, :usage_provider]}
  @enforce_keys [
    :provider,
    :provider_private,
    :call_id,
    :participant_id,
    :activation_id,
    :usage_provider
  ]
  defstruct @enforce_keys ++
              [
                reply_source: :provider,
                guardrails: nil,
                tool_registry: nil,
                tool_invocation_options: nil,
                remote_mcp: nil
              ]

  @type t :: %__MODULE__{
          provider: {module(), keyword()},
          provider_private: keyword(),
          call_id: String.t(),
          participant_id: String.t(),
          activation_id: String.t() | nil,
          reply_source: :provider | :agent,
          guardrails: nil | keyword(),
          tool_registry: nil | Vxpipe.AgentRuntime.ToolRegistry.t(),
          tool_invocation_options: nil | keyword(),
          remote_mcp: nil | keyword(),
          usage_provider: ProviderContext.t()
        }

  def configure(provider, options) do
    if Runtime.session?(provider) do
      with {:ok, _config} <- Runtime.config(provider, options), do: {:ok, options}
    else
      with {:ok, _descriptor} <- describe(provider, options), do: {:ok, options}
    end
  end

  def provider({provider, options} = selected, settings) do
    with nil <- Keyword.get(settings, :transport),
         nil <- Keyword.get(settings, :transport_options),
         nil <- Keyword.get(settings, :wire_module),
         nil <- Keyword.get(settings, :wire_options),
         {:ok, _descriptor} <- describe(provider, options) do
      {:ok, selected, []}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def provider({session, _} = selected, settings, :speech_with_llm) do
    if Runtime.session?(session),
      do: Runtime.activate(selected, settings, :speech_with_llm),
      else: {:error, :invalid_configuration}
  end

  def provider({session, _} = selected, settings, %SpeechToSpeechActivation{} = activation) do
    if Runtime.session?(session) do
      Runtime.activate(selected, settings, activation)
    else
      with {:ok, selected, private} <- provider(selected, settings) do
        {:ok, selected, Keyword.put(private, :activation, activation)}
      end
    end
  end

  def usage_identity(provider, options) do
    with {:ok, descriptor} <- describe(provider, options) do
      {:ok,
       [
         name: identity_label(descriptor.usage_identity.provider),
         model: identity_label(descriptor.usage_identity.model)
       ]}
    else
      _invalid -> {:error, :invalid_usage_identity}
    end
  end

  defp describe(provider, options) do
    with true <- Offering.implements?(provider, configure: 1),
         {:ok, %Descriptor{} = descriptor} <- provider.configure(options),
         true <- TwoWay.descriptor_kind?(descriptor.kind) do
      {:ok, descriptor}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp identity_label(value) when is_atom(value), do: Atom.to_string(value)
  defp identity_label(value) when is_binary(value), do: value
end

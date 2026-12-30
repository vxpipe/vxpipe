defmodule Vxpipe.CallEngine.SpeechToTextRuntime do
  @moduledoc false

  alias Vxpipe.CallEngine.Speech.{LocalBinding, NativeBinding, STTBinding, STTOfferings}

  @derive {Inspect, only: [:call_id, :participant_id, :activation_id, :usage_provider]}
  @enforce_keys [
    :provider,
    :provider_private,
    :media_ingress,
    :call_id,
    :participant_id,
    :activation_id,
    :usage_provider
  ]
  defstruct @enforce_keys ++ [activity_agent_id: nil, reporting_only?: false]

  @type t :: %__MODULE__{
          provider: {module(), term()},
          provider_private: keyword(),
          media_ingress: keyword(),
          call_id: String.t(),
          participant_id: String.t(),
          activation_id: String.t() | nil,
          usage_provider: Vxpipe.CallEngine.Usage.ProviderContext.t(),
          reporting_only?: boolean(),
          activity_agent_id: String.t() | nil
        }

  @doc false
  def conversation(
        %Vxpipe.CallEngine.Flow.CapabilitySelection{kind: :speech_to_text, vad: vad},
        {provider, options},
        private
      )
      when is_boolean(vad) do
    public = [provider: provider, options: options, vad: vad]

    with {:ok, descriptor} <- Vxpipe.CallEngine.Speech.ConversationalSTT.configure(public) do
      settings = [
        recognizer: provider,
        recognizer_options: options,
        recognizer_private: private,
        activity_options: Keyword.get(private, :activity_options, [])
      ]

      settings = STTOfferings.final_wait(provider, descriptor) ++ settings

      {:ok, {Vxpipe.CallEngine.Speech.ConversationalSTT, public}, settings}
    end
  end

  def conversation(_selection, _provider, _private), do: {:error, :invalid_configuration}

  def provider({provider, config}, settings) when is_struct(config) do
    if STTBinding.stream?(provider) do
      STTBinding.runtime(provider, config, settings)
    else
      with {:ok, public, private, _} <- NativeBinding.runtime(:stt, provider, config, settings),
           do: {:ok, public, private}
    end
  end

  def provider(selected, settings) do
    with {:ok, public, private, _} <- LocalBinding.runtime(:stt, selected, settings),
         do: {:ok, public, private}
  end

  def usage_identity(provider, config) when is_struct(config) do
    if STTBinding.stream?(provider) do
      usage_identity(provider, provider.public_options(config))
    else
      case NativeBinding.public(:stt, provider, config) do
        {:ok, _offer, public} -> usage_identity(provider, public)
        _ -> {:error, :invalid_usage_identity}
      end
    end
  end

  def usage_identity(provider, options) do
    cond do
      function_exported?(provider, :configure, 1) ->
        with {:ok, %{kind: :stt} = descriptor} <- provider.configure(options) do
          {:ok,
           [
             name: identity_label(descriptor.usage_identity.provider),
             model: identity_label(descriptor.usage_identity.model)
           ]}
        else
          _ -> {:error, :invalid_usage_identity}
        end

      function_exported?(provider, :usage_identity, 1) ->
        case provider.usage_identity(options) do
          identity when is_list(identity) -> {:ok, identity}
          _invalid -> {:error, :invalid_usage_identity}
        end

      true ->
        {:error, :invalid_usage_identity}
    end
  end

  defp identity_label(value) when is_atom(value), do: Atom.to_string(value)
  defp identity_label(value) when is_binary(value), do: value
end

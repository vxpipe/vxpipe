defmodule Vxpipe.CallEngine.PlanStartup.AgentTranscription do
  @moduledoc "Resolves the agent's own finite recognizer separately from microphone ingress."

  alias Vxpipe.CallEngine.{Error, SpeechToTextRuntime}
  alias Vxpipe.CallEngine.Flow.TranscriptRequirements
  alias Vxpipe.CallEngine.Media.RoomFormat
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.ClipRecognition

  @enforce_keys [:binding, :usage_provider]
  @derive {Inspect, only: [:usage_provider]}
  defstruct @enforce_keys

  def validate(plan, agent, options) do
    selection = agent.capabilities.speech_to_text
    source = purpose(plan, agent.flow_key)
    required? = TranscriptRequirements.requires_output?(agent.capabilities.speech_to_speech)

    cond do
      not valid_source?(source, required?, not is_nil(selection)) ->
        invalid(agent)

      required? and
          not TranscriptRequirements.opening_allowed?(
            agent.capabilities.speech_to_speech,
            agent.first_message
          ) ->
        invalid(agent)

      is_nil(selection) ->
        :ok

      true ->
        validate_clip(plan, agent, selection, options)
    end
  end

  @doc false
  def valid_source?(:none, true, false), do: true
  def valid_source?(:agent_stt, true, true), do: true
  def valid_source?(source, false, false) when source in [nil, :sts], do: true
  def valid_source?(_, _, _), do: false

  @doc false
  def compatible?(opening, rate, rate), do: opening != :fixed
  def compatible?(_, _, _), do: false

  defp validate_clip(plan, agent, selection, options) do
    room = RoomFormat.from_options(options)

    with %{capabilities: %{speech_to_text: ^selection}} <-
           Map.get(plan.participants, agent.flow_key),
         {:ok, descriptor} <-
           ClipRecognition.describe(selection, agent.capabilities.speech_to_speech),
         :ok <- RoomFormat.validate(room),
         true <- compatible?(agent.first_message, descriptor.format.sample_rate, room.sample_rate) do
      :ok
    else
      _ -> invalid(agent)
    end
  end

  def purpose(%{transcript_policy: :selected, transcript_sources: %{outputs: outputs}}, key),
    do: Map.get(outputs, key)

  def purpose(_, _), do: nil

  def prepare(plan, agent, options) do
    with :ok <- validate(plan, agent, options) do
      bind(plan, agent, agent.capabilities.speech_to_text, options)
    end
  end

  defp bind(_, _, nil, _), do: {:ok, nil}

  defp bind(plan, agent, selection, options) do
    tenant = plan.tenant_id

    with {:ok, {adapter, config} = provider, settings} <-
           SpeechProviderResolution.resolve_provider(selection, tenant, options, :speech_to_text),
         {:ok, descriptor} <-
           ClipRecognition.describe(selection, agent.capabilities.speech_to_speech),
         {:ok, binding} <- ClipRecognition.bind(selection, provider, settings, descriptor.format),
         {:ok, usage} <-
           SpeechProviderResolution.usage_provider(
             tenant,
             selection,
             SpeechToTextRuntime.usage_identity(adapter, config)
           ) do
      {:ok, %__MODULE__{binding: binding, usage_provider: usage}}
    else
      _ -> invalid(agent)
    end
  end

  defp invalid(agent) do
    {:error,
     Error.new(
       :unsupported_call_plan,
       "The agent cannot transcribe played speech with this selection.",
       details: %{
         "path" => ["participants", agent.flow_key, "capabilities", "speech_to_text"],
         "purpose" => "agent_transcription",
         "reason" =>
           "Check transcription support, room sample rate, credentials and opening requirements."
       }
     )}
  end
end

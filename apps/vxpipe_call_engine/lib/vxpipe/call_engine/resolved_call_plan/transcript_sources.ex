defmodule Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources do
  @moduledoc "Stable transcript ownership, keyed by Flow participants rather than activation IDs."

  alias Vxpipe.CallEngine.{CapabilityCatalog, FlowValidation}
  alias Vxpipe.CallEngine.Flow.{CapabilitySelection, TranscriptRequirements, TransferTurnControl}
  alias Vxpipe.CallEngine.ResolvedCallPlan.{Capabilities, Participant}
  alias Vxpipe.CallEngine.Speech.ResponsePath

  @enforce_keys [:entry_caller, :caller, :outputs]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          entry_caller: String.t(),
          caller: :human_stt | :sts | :none,
          outputs: %{String.t() => :sts | :agent_stt | :none}
        }

  def new(entry, requirements) do
    %__MODULE__{
      entry_caller: entry,
      caller: requirements.caller,
      outputs: requirements.outputs
    }
  end

  @doc "Legacy plans omit both pins. A selected plan must describe the exact active participants."
  def valid?(plan, context \\ :startup)

  def valid?(%{transcript_policy: nil, transcript_sources: nil} = plan, _context),
    do: legacy?(plan)

  def valid?(
        %{
          transcript_policy: :selected,
          transcript_sources: %__MODULE__{} = sources,
          entry_caller: entry,
          entry_receiver: receiver,
          participants: participants
        } = plan,
        context
      )
      when is_map(participants) and entry != receiver do
    with %Participant{kind: :human, flow_key: ^entry} = caller <- Map.get(participants, entry),
         %Participant{kind: kind} when kind in [:agent, :human] <- Map.get(participants, receiver),
         true <- Enum.all?(participants, &valid_participant?/1),
         true <- valid_identities?(participants),
         true <- TransferTurnControl.valid_plan?(plan),
         true <- valid_bindings?(plan, context) do
      requirements = requirements(participants, caller)

      TranscriptRequirements.resolved?(requirements) and
        Enum.all?(participants, &valid_output?(&1, requirements.outputs)) and
        sources == new(entry, requirements)
    else
      _ -> false
    end
  end

  def valid?(plan, _context),
    do:
      not Map.has_key?(plan, :transcript_policy) and not Map.has_key?(plan, :transcript_sources) and
        legacy?(plan)

  # Legacy writers never compiled a microphone selection on an agent.
  # The retired output_speech_to_text field is upgraded separately.
  defp legacy?(%{participants: participants}) when is_map(participants) do
    Enum.all?(participants, fn
      {_, %{kind: :agent, capabilities: capabilities}} when is_map(capabilities) ->
        is_nil(Map.get(capabilities, :speech_to_text)) and
          not TranscriptRequirements.requires_output?(Map.get(capabilities, :speech_to_speech))

      {_, %{kind: :agent}} ->
        false

      _ ->
        true
    end)
  end

  defp legacy?(_), do: true

  @doc "Effective caller and output labels for one speech agent in an authorized inspection."
  def for_agent(plan, key) do
    case Map.get(plan.participants, key) do
      %Participant{kind: :agent, flow_key: ^key, model_type: :speech_to_speech} = agent ->
        labels(plan, agent)

      _ ->
        nil
    end
  end

  defp labels(
         %{
           transcript_policy: :selected,
           entry_caller: entry,
           transcript_sources: %__MODULE__{entry_caller: entry, caller: caller, outputs: outputs}
         },
         agent
       )
       when is_map(outputs) do
    inspection_pair(caller, Map.get(outputs, agent.flow_key))
  end

  # Before pins, a Live 3 agent used the provider's caller text even when
  # the very same call used a separate recognizer for another agent.
  defp labels(%{transcript_policy: nil, transcript_sources: nil} = plan, agent) do
    with %Participant{kind: :human} = human <- Map.get(plan.participants, plan.entry_caller),
         %{} = speech <- agent.capabilities.speech_to_speech do
      reply = :speech_to_speech |> ResponsePath.resolve(speech) |> ResponsePath.reply_source()
      {ResponsePath.caller_source(reply, not is_nil(human.capabilities.speech_to_text)), :sts}
    else
      _ -> nil
    end
  end

  defp labels(_, _), do: nil

  @doc false
  def inspection_pair(caller, output)
      when caller in [:human_stt, :sts] and output in [:sts, :agent_stt, :none],
      do: {caller, output}

  def inspection_pair(_, _), do: nil

  @doc "Only an optional reporting stream can fail without losing caller turns or control."
  def reporting_only?(
        %{transcript_sources: %__MODULE__{caller: :human_stt, entry_caller: key}} = plan,
        %Participant{flow_key: key} = human
      ) do
    requirements = requirements(plan.participants, human)

    requirements.required_by == [] and requirements.unresolved == [] and
      Enum.all?(plan.participants, fn
        {_, %Participant{kind: :agent} = agent} -> is_nil(agent.capabilities.llm)
        _ -> true
      end)
  end

  def reporting_only?(_, _), do: false

  defp requirements(participants, caller) do
    agents =
      for {key, %Participant{kind: :agent} = agent} <- participants,
          do: {key, agent.model_type, agent.capabilities.speech_to_speech}

    TranscriptRequirements.resolve(agents, caller.capabilities.speech_to_text, participants)
  end

  defp valid_identities?(participants) do
    ids = Enum.map(participants, fn {_key, participant} -> participant.participant_id end)

    Enum.uniq(ids) == ids and
      Enum.all?(ids, fn id ->
        match?(
          {:ok, _},
          FlowValidation.identifier(id, :unsupported_call_plan, "Invalid participant", [])
        )
      end)
  end

  # Embedded callers inject credentials at startup. Stored hosted calls must pin
  # their credential identities. The actual lookup still runs in CredentialSource.
  defp valid_bindings?(%{credential_bindings: nil}, :startup), do: true

  defp valid_bindings?(%{credential_bindings: bindings, tenant_id: tenant} = plan, _context)
       when is_map(bindings) or is_nil(bindings) do
    Enum.all?(plan.participants, fn {_key, participant} ->
      capabilities = participant.capabilities

      Enum.all?([capabilities.speech_to_text, capabilities.speech_to_speech], fn
        nil ->
          true

        selection ->
          not CapabilityCatalog.credential_required?(selection) or
            valid_binding?(
              Map.get(bindings || %{}, {selection.provider, selection.credential_name}),
              tenant
            )
      end)
    end)
  end

  defp valid_bindings?(_plan, _context), do: false

  defp valid_binding?(%{"scope" => scope, "tenant_key" => key, "id" => id} = binding, tenant)
       when is_binary(id) and byte_size(id) > 0 and map_size(binding) == 3,
       do: {scope, key} in [{"platform", nil}, {"tenant", tenant}]

  defp valid_binding?(_, _), do: false

  defp valid_output?(
         {key, %Participant{kind: :agent, capabilities: caps, first_message: mode}},
         outputs
       ) do
    source = Map.get(outputs, key)

    (source not in [:agent_stt, :none] or
       TranscriptRequirements.opening_allowed?(caps.speech_to_speech, mode)) and
      case source do
        :agent_stt ->
          match?(
            {:ok, _},
            Vxpipe.CallEngine.Speech.ClipRecognition.describe(
              caps.speech_to_text,
              caps.speech_to_speech
            )
          )

        _ ->
          is_nil(caps.speech_to_text)
      end
  end

  defp valid_output?(_, _), do: true

  defp valid_participant?(
         {key,
          %Participant{
            flow_key: key,
            kind: :agent,
            model_type: mode,
            capabilities: %Capabilities{speech_to_speech: sts}
          }}
       )
       when mode in [:llm, :speech_to_speech] do
    case mode do
      :speech_to_speech -> valid_selection?(sts, :speech_to_speech)
      :llm -> is_nil(sts)
    end
  end

  defp valid_participant?(
         {key,
          %Participant{
            flow_key: key,
            kind: :human,
            capabilities: %Capabilities{speech_to_speech: nil, speech_to_text: stt}
          }}
       ),
       do: is_nil(stt) or valid_selection?(stt, :speech_to_text)

  defp valid_participant?(
         {"__entry__",
          %Participant{
            flow_key: "__entry__",
            kind: :entry,
            capabilities: %Capabilities{speech_to_text: nil, speech_to_speech: nil}
          }}
       ),
       do: true

  defp valid_participant?(_), do: false

  defp valid_selection?(%CapabilitySelection{kind: kind} = selection, kind),
    do: CapabilitySelection.validate(selection, []) == :ok

  defp valid_selection?(_, _), do: false
end

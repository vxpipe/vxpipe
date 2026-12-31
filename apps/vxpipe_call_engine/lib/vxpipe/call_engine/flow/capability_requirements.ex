defmodule Vxpipe.CallEngine.Flow.CapabilityRequirements do
  @moduledoc "Resolves model consumers to selections and their editable source paths."

  alias Vxpipe.CallEngine.{CapabilityCatalog, Flow}

  alias Vxpipe.CallEngine.Flow.{
    Capabilities,
    CapabilitySelection,
    Guardrails,
    TranscriptRequirements
  }

  alias Vxpipe.CallEngine.Speech.ResponsePath

  def transcripts(%Flow{} = flow) do
    TranscriptRequirements.resolve(
      transcript_agents(flow),
      flow.default_capabilities.speech_to_text,
      flow.participants
    )
  end

  @doc "Return the selected sources and whether every agent already uses them under legacy rules."
  def transcript_choices(%Flow{} = flow) do
    agents = transcript_agents(flow)

    requirements =
      transcripts(flow)

    if TranscriptRequirements.resolved?(requirements) and
         Enum.all?(requirements.outputs, &valid_output?(flow, &1)) do
      sources =
        Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources.new(flow.entry_caller, requirements)

      {:ok, sources, Enum.all?(agents, &same_sources?(&1, requirements))}
    else
      {:error, :invalid_transcript_sources}
    end
  end

  defp valid_output?(_, {_, :sts}), do: true

  defp valid_output?(flow, {key, :agent_stt}) do
    agent = Map.fetch!(flow.participants, key)
    selection = agent_selection(agent, flow)

    not is_nil(selection) and
      output_problem(agent, flow.default_capabilities, selection, []) == []
  end

  defp valid_output?(flow, {key, :none}),
    do: opening_problem(flow.participants[key], flow.default_capabilities) == []

  defp valid_output?(_, _), do: false

  defp agent_selection(%{inherit_speech_to_text: true}, flow) do
    case flow.default_capabilities.speech_to_text do
      nil -> nil
      selection -> %{selection | vad: false}
    end
  end

  defp agent_selection(agent, _flow), do: agent.capabilities.speech_to_text

  # Preserve the difference between an omitted field and an explicit false
  # before normalized selections drop that distinction.
  def validate_agent_fields(defaults, participants, inputs) do
    for {key, :speech_to_speech, speech} <-
          transcript_agents(Map.put(defaults, :participants, participants)),
        TranscriptRequirements.requires_output?(speech),
        reduce: :ok do
      :ok ->
        selection =
          inputs |> Map.fetch!(key) |> fetch_cap(:capabilities) |> fetch_cap(:speech_to_text)

        CapabilitySelection.validate_agent_transcription(selection, [
          "participants",
          key,
          "capabilities",
          "speech_to_text"
        ])

      error ->
        error
    end
  end

  defp same_sources?({_key, :llm, _}, _requirements), do: true

  defp same_sources?({key, :speech_to_speech, speech}, requirements) do
    reply = :speech_to_speech |> ResponsePath.resolve(speech) |> ResponsePath.reply_source()
    previous = ResponsePath.caller_source(reply, requirements.caller == :human_stt)

    TranscriptRequirements.matches_legacy?(
      previous,
      requirements.caller,
      Map.fetch!(requirements.outputs, key)
    )
  end

  defp transcript_agents(flow) do
    for {key, %{kind: :agent} = agent} <- flow.participants do
      {speech, _path} =
        response_binding(agent.capabilities, flow.default_capabilities, :speech_to_speech, key)

      {key, model_type(agent, flow), speech}
    end
  end

  def consumers(%Flow{} = flow, requirements \\ nil) do
    requirements = requirements || transcripts(flow)

    flow.participants
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {_key, participant} ->
      owned = runtimes(participant, flow, requirements)

      owned ++
        shared_uses(participant, owned, flow, requirements) ++ guardrail_use(participant, flow)
    end)
  end

  def model_type(agent, flow), do: agent.model_type || flow.default_model_type

  def response_kinds(mode, speech),
    do: mode |> ResponsePath.resolve(speech) |> ResponsePath.kinds()

  @doc """
  Response uses for one agent, shared by compiled and raw consumers.

  Takes the participant id, the effective response type and the agent and
  default capabilities, which may each be a `%Capabilities{}` struct, a raw
  capabilities map with string or atom keys, or `nil`. Returns the same
  `{selection, path}` bindings as `response_binding/4` as `:agent_reply` use
  records.
  """
  @spec response_uses(String.t(), :llm | :speech_to_speech, term(), term()) :: [
          %{
            owner: String.t(),
            purpose: :agent_reply,
            kind: atom(),
            status: :required,
            selection: term(),
            path: [String.t()]
          }
        ]
  def response_uses(participant_id, effective_type, agent_caps, default_caps) do
    {speech, _path} =
      response_binding(agent_caps, default_caps, :speech_to_speech, participant_id)

    kinds = response_kinds(effective_type, speech)
    uses_for_kinds(participant_id, kinds, agent_caps, default_caps)
  end

  @doc """
  Selects one response binding and its authored path.

  Shared by compiled `Flow`/`Participant` values and raw stored source maps so
  the compiler and voice summaries cannot diverge. `agent_caps` and
  `default_caps` may each be a `%Capabilities{}` struct, a raw capabilities
  map with string or atom keys, or `nil`. `kind` is a known capability atom.
  A `nil` override falls back to the default, mirroring the previous
  `override || default` rule without re-implementing it per consumer.
  """
  @spec response_binding(term(), term(), atom(), String.t()) :: {term(), [String.t()]}
  def response_binding(agent_caps, default_caps, kind, participant_id)
      when kind in [
             :llm,
             :text_to_speech,
             :speech_to_speech,
             :speech_to_text,
             :decisions
           ] do
    key = Atom.to_string(kind)
    override = fetch_cap(agent_caps, kind)

    if not is_nil(override) do
      {override, ["participants", participant_id, "capabilities", key]}
    else
      {fetch_cap(default_caps, kind), ["defaults", "capabilities", key]}
    end
  end

  @doc """
  Response voice uses for one agent, shared by compiled and raw consumers.

  Only agents with an effective model type contribute a reply voice.
  """
  @spec voice_uses(term(), term(), term(), term(), String.t()) :: [
          %{
            owner: String.t(),
            purpose: :agent_reply,
            kind: atom(),
            status: :required,
            selection: term(),
            path: [String.t()]
          }
        ]
  def voice_uses(agent_type, default_type, agent_caps, default_caps, participant_id) do
    case normalize_model_type(agent_type) || normalize_model_type(default_type) do
      nil ->
        []

      effective ->
        response_uses(participant_id, effective, agent_caps, default_caps)
        |> Enum.filter(&(&1.kind != :llm))
    end
  end

  defp uses_for_kinds(participant_id, kinds, agent_caps, default_caps) do
    for kind <- kinds do
      {selection, path} = response_binding(agent_caps, default_caps, kind, participant_id)

      use_for(participant_id, :agent_reply, kind, :required, selection, path)
    end
  end

  defp fetch_cap(%Capabilities{} = caps, kind), do: Capabilities.ref(caps, kind)

  defp fetch_cap(caps, kind) when is_map(caps) do
    case Map.fetch(caps, Atom.to_string(kind)) do
      {:ok, value} when not is_nil(value) ->
        value

      _otherwise ->
        case Map.fetch(caps, kind) do
          {:ok, value} -> value
          :error -> nil
        end
    end
  end

  defp fetch_cap(_caps, _kind), do: nil

  defp normalize_model_type(:llm), do: :llm
  defp normalize_model_type(:speech_to_speech), do: :speech_to_speech
  defp normalize_model_type("llm"), do: :llm
  defp normalize_model_type("speech_to_speech"), do: :speech_to_speech
  defp normalize_model_type(_other), do: nil

  def planned_model_type(%{model_type: type}) when type in [:llm, :speech_to_speech], do: type
  def planned_model_type(%{capabilities: %{speech_to_speech: nil}}), do: :llm
  def planned_model_type(_native), do: :speech_to_speech

  def responses(agent, flow) do
    response_uses(
      agent.flow_key,
      model_type(agent, flow),
      agent.capabilities,
      flow.default_capabilities
    )
  end

  def runtimes(participant, flow, requirements \\ nil)

  def runtimes(%{kind: :agent, flow_key: key} = agent, flow, requirements) do
    active = responses(agent, flow)

    if Map.get((requirements || transcripts(flow)).outputs, key) == :agent_stt do
      path = ["participants", key, "capabilities", "speech_to_text"]
      selection = agent_selection(agent, flow)
      active ++ [use_for(key, :agent_transcription, :speech_to_text, :required, selection, path)]
    else
      active
    end
  end

  def runtimes(%{kind: :human, flow_key: key} = human, %{entry_caller: key} = flow, requirements) do
    required? = (requirements || transcripts(flow)).required_by != []

    [
      resolve(
        human,
        flow,
        :speech_to_text,
        :caller_recognition,
        if(required?, do: :required, else: :optional)
      )
    ]
  end

  def runtimes(%{kind: :human} = human, flow, _requirements) do
    transcription = resolve(human, flow, :speech_to_text, :staff_transcription, :optional)

    if Flow.Participant.transfer_destination?(human) and
         not Flow.PhoneHandler.direct_only?(flow, human.flow_key) do
      [transcription, resolve(human, flow, :text_to_speech, :staff_briefing, :required)]
    else
      [transcription]
    end
  end

  def runtimes(%{kind: :entry, opening: %{type: :text}} = entry, flow, _requirements) do
    [resolve(entry, flow, :text_to_speech, :opening, :required)]
  end

  def runtimes(%{kind: :entry}, _flow, _requirements), do: []

  defp shared_uses(%{kind: :agent} = agent, owned, flow, requirements) do
    for use <- owned, purpose <- shared_purposes(agent, use.kind, flow, requirements) do
      %{use | purpose: purpose, status: :shared}
    end
  end

  defp shared_uses(_participant, _owned, _flow, _requirements), do: []

  defp shared_purposes(agent, kind, flow, requirements) do
    first_message? =
      agent.first_message == :generated or
        (agent.first_message == :fixed and kind != :llm)

    for {purpose, true} <- [
          {:first_message, first_message?},
          {:caller_idle, kind in [:llm, :text_to_speech]},
          {:action_announcement, kind == :text_to_speech},
          {:transfer_recovery, kind == :text_to_speech and transfers_to_staff?(agent, flow)},
          {:native_caller_evidence, kind == :speech_to_speech and requirements.caller == :sts}
        ],
        do: purpose
  end

  defp transfers_to_staff?(agent, flow) do
    Enum.any?(agent.transfers, fn key ->
      match?(%{kind: :human, connection: %{admission: :transfer}}, flow.participants[key])
    end)
  end

  defp guardrail_use(participant, flow) do
    List.wrap(decisions_use(participant, flow.default_capabilities.decisions))
  end

  def decisions_use(%{kind: :agent} = agent, selection) do
    unless Guardrails.empty?(agent.guardrails) do
      use_for(agent.flow_key, :guardrails, :decisions, :required, selection, [
        "defaults",
        "capabilities",
        "decisions"
      ])
    end
  end

  def decisions_use(_participant, _selection), do: nil

  def unsupported_guardrail_event(%{kind: :agent} = agent, :speech_to_speech) do
    Enum.find([:before_turn, :after_turn], &(Map.fetch!(agent.guardrails, &1) != []))
  end

  def unsupported_guardrail_event(_participant, _type), do: nil

  defp resolve(participant, flow, kind, purpose, status) do
    {selection, path} =
      response_binding(
        participant.capabilities,
        flow.default_capabilities,
        kind,
        participant.flow_key
      )

    use_for(participant.flow_key, purpose, kind, status, selection, path)
  end

  defp use_for(owner, purpose, kind, status, selection, path) do
    %{
      owner: owner,
      purpose: purpose,
      kind: kind,
      status: status,
      selection: selection,
      path: path
    }
  end

  @missing_purposes [:agent_reply, :guardrails, :caller_recognition, :staff_briefing, :opening]
  @saved_purposes Enum.map([:agent_transcription | @missing_purposes], &Atom.to_string/1)
  @missing_model "A required model is missing."
  @blocked_output "This model requires agent speech recognition, which is not yet available."

  def stored_model_issue?(%{
        "code" => "missing_model_selection",
        "message" => @missing_model,
        "details" => %{"purpose" => purpose, "path" => [_ | _]}
      }),
      do: purpose in @saved_purposes

  def stored_model_issue?(%{
        "code" => "unsupported_call_plan",
        "message" => @blocked_output,
        "details" => %{
          "purpose" => "agent_transcription",
          "consumer" => key,
          "path" => ["participants", key, "capabilities", "speech_to_text"]
        }
      })
      when is_binary(key), do: true

  def stored_model_issue?(%{
        "code" => "unsupported_call_plan",
        "message" => reason,
        "details" => %{
          "purpose" => "agent_transcription",
          "reason" => reason,
          "consumer" => key,
          "path" => ["participants", key | tail]
        }
      })
      when is_binary(key) and
             tail in [["capabilities", "speech_to_text"], ["first_message", "mode"]],
      do: true

  def stored_model_issue?(_), do: false

  def missing_models(flow, requirements \\ nil, policy \\ :selected) do
    requirements = requirements || transcripts(flow)

    issues =
      for %{status: :required, selection: nil, purpose: purpose} = use <-
            consumers(flow, requirements),
          purpose in @missing_purposes or
            (purpose == :agent_transcription and policy == :selected) do
        {path, reason} =
          case purpose do
            :staff_briefing ->
              {use.path,
               "#{use.owner} needs a briefing voice. Choose Text-to-Speech on this participant or in Call settings → Models."}

            :caller_recognition ->
              {use.path,
               "This flow requires caller speech recognition. Choose a model in Call settings → Models → Speech to text."}

            :guardrails ->
              {use.path, "#{use.owner} requires #{use.kind} for guardrails."}

            :agent_transcription ->
              {use.path, "#{use.owner} needs its own speech-to-text model for played audio."}

            :agent_reply ->
              {use.path, "#{use.owner} requires #{use.kind} for agent replies."}

            :opening ->
              {["participants", "__entry__", "opening"],
               "Choose an Entry voice or set Call settings → Models → Text-to-Speech for the spoken opening."}
          end

        Vxpipe.CallEngine.Error.new(:missing_model_selection, @missing_model,
          details: missing_details(use, path, reason, requirements)
        )
      end

    group_issues(issues) ++ output_issues(flow, requirements, policy)
  end

  defp output_issues(flow, requirements, :selected) do
    for {key, source} <- Enum.sort(requirements.outputs),
        source in [:agent_stt, :none],
        agent = flow.participants[key],
        path = ["participants", key, "capabilities", "speech_to_text"],
        {path, reason} <-
          output_problem(agent, flow.default_capabilities, agent_selection(agent, flow), path) do
      Vxpipe.CallEngine.Error.new(:unsupported_call_plan, reason,
        details: %{
          "consumer" => key,
          "path" => path,
          "purpose" => "agent_transcription",
          "reason" => reason
        }
      )
    end
  end

  defp output_issues(_, requirements, _), do: blocked_outputs(requirements.outputs)

  defp opening_problem(agent, defaults) do
    {speech, _} =
      response_binding(agent.capabilities, defaults, :speech_to_speech, agent.flow_key)

    if TranscriptRequirements.opening_allowed?(speech, agent.first_message) do
      []
    else
      [
        {["participants", agent.flow_key, "first_message", "mode"],
         "Choose Wait for input for this speech model."}
      ]
    end
  end

  defp output_problem(agent, defaults, nil, _), do: opening_problem(agent, defaults)

  defp output_problem(agent, defaults, selection, path) do
    {speech, _} =
      response_binding(agent.capabilities, defaults, :speech_to_speech, agent.flow_key)

    case Vxpipe.CallEngine.Speech.ClipRecognition.describe(selection, speech) do
      {:ok, _} ->
        opening_problem(agent, defaults)

      _ ->
        [{path, "Choose a compatible speech-to-text model for agent audio without caller VAD."}]
    end
  end

  defp group_issues(issues) do
    by_path = Enum.group_by(issues, & &1.details["path"])

    for first <- Enum.uniq_by(issues, & &1.details["path"]) do
      case Map.fetch!(by_path, first.details["path"]) do
        [_] ->
          first

        group ->
          consumers = Enum.uniq(Enum.map(group, & &1.details["consumer"]))
          reasons = Enum.map(group, &Map.take(&1.details, ["consumer", "purpose", "reason"]))

          details =
            Map.merge(first.details, %{
              "consumers" => consumers,
              "requirements" => reasons,
              "reason" => Enum.map_join(reasons, " ", & &1["reason"])
            })

          %{first | details: details}
      end
    end
  end

  defp blocked_outputs(outputs) do
    for {key, source} <- Enum.sort(outputs), source in [:agent_stt, :none] do
      Vxpipe.CallEngine.Error.new(
        :unsupported_call_plan,
        @blocked_output,
        details: %{
          "path" => ["participants", key, "capabilities", "speech_to_text"],
          "consumer" => key,
          "purpose" => "agent_transcription",
          "reason" => "#{key} requires agent speech recognition, which is not yet available."
        }
      )
    end
  end

  defp missing_details(use, path, reason, requirements) do
    details = %{
      "path" => path,
      "consumer" => use.owner,
      "purpose" => Atom.to_string(use.purpose),
      "reason" => reason
    }

    if use.purpose == :caller_recognition do
      requiring =
        for {agent, cause} <- requirements.required_by,
            do: %{"agent" => agent, "reason" => Atom.to_string(cause)}

      labels =
        Enum.map_join(requirements.required_by, ", ", fn {agent, cause} ->
          "#{agent} (#{caller_reason(cause)})"
        end)

      Map.merge(details, %{
        "required_by" => requiring,
        "reason" => reason <> " Required by " <> labels <> "."
      })
    else
      details
    end
  end

  defp caller_reason(:llm_tts), do: "LLM and text-to-speech"
  defp caller_reason(:external), do: "external turn control"
  defp caller_reason(:hybrid), do: "hybrid turn control"
  defp caller_reason(:input_stt), do: "no native caller transcript"

  def credential_groups(flow, requirements \\ nil) do
    flow
    |> consumers(requirements)
    |> Enum.filter(&(&1.selection && CapabilityCatalog.credential_required?(&1.selection)))
    |> Enum.group_by(&{&1.selection.provider, &1.selection.credential_name})
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  def credentials(flow) do
    for [first | _] <- credential_groups(flow), do: {first.selection, first.path}
  end
end

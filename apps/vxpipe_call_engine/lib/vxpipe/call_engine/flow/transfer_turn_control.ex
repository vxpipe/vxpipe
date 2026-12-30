defmodule Vxpipe.CallEngine.Flow.TransferTurnControl do
  @moduledoc false

  alias Vxpipe.CallEngine.Error
  alias Vxpipe.CallEngine.Flow.{CapabilityRequirements, KeypadAction, PhoneHandler}

  def valid_plan?(%{participants: participants, phone_handler: handler} = plan)
      when is_nil(handler) or is_struct(handler, PhoneHandler) do
    Enum.all?(participants, fn
      {_key, %{transfers: transfers, keypad_actions: actions}}
      when is_list(transfers) and is_list(actions) ->
        Enum.all?(transfers, &is_binary/1) and Enum.all?(actions, &is_struct(&1, KeypadAction))

      _ ->
        false
    end) and issues(plan) == []
  end

  def valid_plan?(_), do: false

  @activity_error "The transfer destination cannot receive caller activity."

  def stored_model_issue?(%{
        "code" => "unsupported_call_plan",
        "message" => @activity_error,
        "details" => %{"path" => path, "target" => target}
      })
      when is_binary(target) do
    case path do
      ["incoming_call", "phone_handler", "fallback"] -> true
      ["participants", _, "transfers", _] -> true
      ["participants", _, "keypad_actions", _, _, "participant"] -> true
      _ -> false
    end
  end

  def stored_model_issue?(_), do: false

  def issues(flow) do
    # Caller activity is bound to the initial receiver for the life of the call.
    restricted =
      for {key, %{kind: :agent} = agent} <- flow.participants,
          key != flow.entry_receiver,
          %{options: %{"turn_control" => mode}} <- [speech(agent, flow)],
          mode in ["external", "hybrid"],
          into: %{},
          do: {key, mode}

    edges =
      for {key, owner} <- Enum.sort_by(flow.participants, &elem(&1, 0)),
          {target, path} <- transfer_edges(owner),
          do: {target, ["participants", key | path]}

    backup = PhoneHandler.backup(flow.phone_handler)

    for {target, path} <- [{backup, ["incoming_call", "phone_handler", "fallback"]} | edges],
        mode = Map.get(restricted, target) do
      reason =
        "#{target} uses #{mode} turn control. Only the initial handler can receive caller activity. Choose a provider-controlled destination."

      Error.new(
        :unsupported_call_plan,
        @activity_error,
        details: %{"path" => path, "target" => target, "reason" => reason}
      )
    end
  end

  defp speech(%Vxpipe.CallEngine.ResolvedCallPlan.Participant{} = agent, _plan),
    do: agent.capabilities.speech_to_speech

  defp speech(agent, flow) do
    case CapabilityRequirements.responses(agent, flow) do
      [%{kind: :speech_to_speech, selection: selection} | _] -> selection
      _ -> nil
    end
  end

  defp transfer_edges(owner) do
    # Entry's transfers list is synthesized from its handler and keypad actions.
    allowlist =
      for {target, index} <- Enum.with_index(owner.transfers),
          owner.kind == :agent,
          do: {target, ["transfers", Integer.to_string(index)]}

    keypad =
      for %{type: :transfer} = action <- owner.keypad_actions do
        presser = if action.pressed_by == :caller, do: "caller", else: "self"
        {action.participant, ["keypad_actions", presser, action.key, "participant"]}
      end

    allowlist ++ keypad
  end
end

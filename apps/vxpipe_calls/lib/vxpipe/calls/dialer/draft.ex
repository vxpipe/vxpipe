defmodule Vxpipe.Calls.Dialer.Draft do
  @moduledoc """
  Validates a saved editor revision locally. The check contains only stable facts,
  so it can be compared again after the browser finishes requesting the microphone.
  Inventory verification and audio downloads belong to the reserved start.
  """

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{Flow, FlowValidation}
  alias Vxpipe.Calls

  alias Vxpipe.Calls.{
    DataRequestPolicy,
    FlowAuthoring,
    FlowCallerIds,
    FlowCredentials,
    Flows,
    PreparedCallFactory,
    Repositories,
    SavedDraft
  }

  alias Vxpipe.Identity.Principal

  @number "+1234567890"
  @enforce_keys [
    :tenant_key,
    :flow_id,
    :revision,
    :user_id,
    :session_id,
    :source_digest,
    :binding_digest,
    :caller_number,
    :max_duration_ms
  ]
  @derive {Inspect, except: [:session_id, :source_digest, :binding_digest]}
  defstruct @enforce_keys

  def authorize(
        %Principal{
          credential_kind: :browser_session,
          session_public_id: session,
          user_public_id: user
        } = actor,
        tenant
      )
      when is_binary(session) and session != "" and is_binary(user) and user != "" do
    if Calls.authorize_flows(actor, :write, tenant) == :ok, do: :ok, else: {:error, :forbidden}
  end

  def authorize(_, _), do: {:error, :forbidden}

  def check(actor, tenant, id, revision, options, reauthorize \\ &supplied_actor/1) do
    with {:ok, check, _, plan, _, options} <- resolve(actor, tenant, id, revision, options),
         :ok <- reauthorize.(check),
         :ok <- SavedDraft.verify(check, plan, options),
         do: {:ok, check}
  end

  def build(actor, check, options, reauthorize \\ &supplied_actor/1)

  def build(
        %Principal{user_public_id: user, session_public_id: session} = actor,
        %__MODULE__{user_id: user, session_id: session} = check,
        options,
        reauthorize
      ) do
    with {:ok, current, flow, plan, variables, options} <-
           resolve(actor, check.tenant_key, check.flow_id, check.revision, options),
         true <- current == check,
         {:ok, references} <- FlowCallerIds.prepare(flow, check.tenant_key, options),
         :ok <- FlowCallerIds.verify_plan(plan, references),
         {:ok, plan} <- CallEngine.prepare_call_audio(plan, options),
         :ok <- reauthorize.(check),
         :ok <- SavedDraft.verify(check, plan, options) do
      call = PreparedCallFactory.prepared_call(plan, [], variables, options)
      caller = Map.fetch!(flow.participants, flow.entry_caller)

      {:ok,
       %{
         call
         | incoming_from: check.caller_number,
           caller_id_number: check.caller_number,
           incoming_to: caller.connection.number
       }}
    else
      false -> {:error, :stale_bindings}
      error -> error
    end
  end

  def build(_, _, _, _), do: {:error, :forbidden}

  # Direct callers supply an authorized principal. Control also checks that
  # its original browser login is still current after slow preparation.
  defp supplied_actor(_draft), do: :ok

  defp resolve(actor, tenant, id, revision, options) do
    with :ok <- authorize(actor, tenant),
         options = FlowAuthoring.service_options(actor, tenant, options),
         {:ok, saved} <- latest(tenant, id, revision, options),
         {:ok, flow} <- Flow.new(saved.source, resource_id: id, revision: revision),
         :ok <- supported(flow),
         {:ok, number, variables} <- identity(flow),
         :ok <- FlowCredentials.check(flow, tenant, options),
         {:ok, plan} <- PreparedCallFactory.compile(flow, saved, variables, :web, options),
         {:ok, plan} <- DataRequestPolicy.pin(flow, saved, private_plan(plan), options),
         {:ok, plan} <- FlowCredentials.pin(flow, plan, options) do
      check = %__MODULE__{
        tenant_key: tenant,
        flow_id: id,
        revision: revision,
        source_digest: saved.source_digest,
        user_id: actor.user_public_id,
        session_id: actor.session_public_id,
        binding_digest: digest(plan),
        caller_number: number,
        max_duration_ms: plan.max_duration_ms
      }

      {:ok, check, flow, plan, variables, options}
    end
  end

  @doc false
  def current?(requested, stored, next, valid),
    do: valid and requested == stored and stored + 1 == next

  defp latest(tenant, id, revision, options)
       when is_binary(id) and is_integer(revision) and revision > 0 do
    with {:ok, repository} <- Repositories.fetch(options, :flow_repository),
         {:ok, next} <- Repositories.call(repository, :next_revision, [tenant, id]),
         {:ok, saved} <- Flows.fetch(tenant, id, revision, options),
         true <- saved.tenant_key == tenant and saved.flow_id == id do
      cond do
        current?(revision, saved.revision, next, saved.validation_errors == []) -> {:ok, saved}
        saved.validation_errors != [] -> {:error, :invalid_draft}
        true -> {:error, :stale_revision}
      end
    else
      false -> {:error, :stale_revision}
      error -> error
    end
  end

  defp latest(_, _, _, _), do: {:error, :invalid_request}

  defp supported(%{direction: :outgoing}), do: {:error, :outgoing_unsupported}

  defp supported(flow) do
    roots = [
      "__entry__",
      flow.entry_receiver,
      flow.phone_handler && flow.phone_handler.fallback,
      flow.transfer_policy.recovery_destination
    ]

    reachable(flow.participants, roots, MapSet.new())
  end

  defp reachable(_, [], _), do: :ok

  defp reachable(participants, [key | rest], seen) do
    case Map.get(participants, key) do
      nil ->
        reachable(participants, rest, seen)

      %{connection: %{service: :web}} ->
        {:error, :web_staff_unsupported}

      participant ->
        if MapSet.member?(seen, key) do
          reachable(participants, rest, seen)
        else
          keys = for %{type: :transfer, participant: dest} <- participant.keypad_actions, do: dest
          reachable(participants, keys ++ participant.transfers ++ rest, MapSet.put(seen, key))
        end
    end
  end

  defp identity(flow) do
    caller = Map.fetch!(flow.participants, flow.entry_caller)
    if caller.connection.service == :web, do: {:ok, nil, %{}}, else: phone_variables(flow)
  end

  defp phone_variables(flow) do
    section = flow.call_variables.sections["caller"]

    case section && get_in(section.schema, ["properties", "phone_number"]) do
      nil ->
        {:ok, @number, %{}}

      %{"type" => "string"} ->
        {:ok, @number, %{"caller" => %{"phone_number" => @number}}}

      _ ->
        FlowValidation.invalid(
          :invalid_flow,
          "The flow is invalid.",
          ~w(call_variables sections caller schema properties phone_number),
          "must be a string for a phone caller"
        )
    end
  end

  defp private_plan(plan) do
    participants =
      Map.new(plan.participants, fn {key, participant} ->
        {key, put_in(participant.while_present.record_audio, false)}
      end)

    %{
      plan
      | origin: :flow_editor_dialer,
        media_policy: %{plan.media_policy | record_audio: false},
        participants: participants
    }
  end

  # Allocation IDs change on each compilation. Only compare effective external
  # bindings and policy, alongside the immutable stored source digest.
  defp digest(plan) do
    bindings =
      Map.new(plan.participants, fn {key, participant} ->
        tools =
          Map.new(participant.tools, fn {name, tool} ->
            {name, {tool.type, tool.action, tool.remote}}
          end)

        {key, {participant.telephony_service, participant.outbound_from, tools}}
      end)

    fields =
      {bindings, plan.credential_bindings, plan.agent_protocol, plan.tenant_timezone,
       plan.data_requests}

    # Preserve outstanding legacy checks byte for byte while writes are disabled.
    stable =
      case plan.transcript_policy do
        nil -> fields
        :selected -> {fields, :selected, plan.transcript_sources}
      end

    :crypto.hash(:sha256, :erlang.term_to_binary(stable, [:deterministic]))
  end
end

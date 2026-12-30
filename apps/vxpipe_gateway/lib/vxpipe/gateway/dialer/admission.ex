defmodule Vxpipe.Gateway.Dialer.Admission do
  @moduledoc """
  Prepare outside the owner, then gate room startup on the durable binding.
  No public join token, ordinary call row or archive is created.
  """

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.LiveInspection.Buffer
  alias Vxpipe.Calls.{DataDestinations, TelephonyPlanBindings}
  alias Vxpipe.Calls.Dialer.{Control, Meter, Run}
  alias Vxpipe.Gateway.{Dialer, SessionSupervisor}
  alias Vxpipe.Gateway.CallAdmission.CallEngineOptions
  alias Vxpipe.Gateway.Dialer.MediaCleanup
  alias Vxpipe.Gateway.Telephony.OutgoingLegConnector

  @derive {Inspect, only: []}
  defstruct [:room, :completion, :authority, :session, :proof, :caller, :buffer, :plan]

  def prepare(scope, run, options) do
    with meter when is_pid(meter) <- meter(options),
         {:ok, call} <- Control.build(scope, run, options),
         {:ok, runtime} <- CallEngineOptions.build(private_options(options, run, meter), call),
         :ok <- TelephonyPlanBindings.with_active(call.plan, options, fn -> :ok end) do
      source =
        options
        |> Keyword.take([:data_destination_repository, :data_request_repository])
        |> Keyword.put(:dialer_run_id, run.run_id)

      {:ok, call.plan,
       Keyword.merge(runtime,
         dialer_meter: meter,
         data_request_source: {DataDestinations, source}
       )}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp meter(options),
    do: Keyword.get_lazy(options, :dialer_meter, fn -> Process.whereis(Meter) end)

  defp private_options(options, run, meter) do
    runtime =
      Keyword.merge(options,
        managed_cleanup: false,
        archive: [enabled: false],
        recording: [enabled: false]
      )

    case Keyword.get(runtime, :outbound_leg_connector) do
      {OutgoingLegConnector, connector} ->
        private =
          Keyword.merge(Keyword.take(options, [:dialer_transfer_repository]),
            run_id: run.run_id,
            meter: meter
          )

        connector =
          connector
          |> Keyword.drop([:cleanup_scope, :cleanup_options])
          |> Keyword.put(:dialer, private)

        Keyword.put(runtime, :outbound_leg_connector, {OutgoingLegConnector, connector})

      _ ->
        runtime
    end
  end

  def open(scope, run, options, plan, runtime) do
    token = make_ref()

    with {:ok, current} <- Control.fetch(scope, run.id, options),
         true <- current.state == :starting and Run.live?(current, DateTime.utc_now()),
         {:ok, buffer} <-
           DynamicSupervisor.start_child(
             Dialer.Buffers,
             Buffer.dialer(plan, self(), run.expires_at)
           ),
         runtime = Keyword.merge(runtime, dialer_buffer: buffer, call_admission: {self(), token}),
         {:ok, room} <- CallEngine.start_call(plan, runtime) do
      caller = Map.fetch!(plan.participants, plan.entry_caller)

      admission = %__MODULE__{
        plan: plan,
        room: room,
        buffer: buffer,
        proof: make_ref(),
        caller: caller.participant_id
      }

      bind(scope, run, options, admission, token)
    else
      {:error, reason} -> {:error, reason, nil}
      false -> {:error, :cancelled, nil}
    end
  end

  defp bind(scope, run, options, admission, token) do
    %{room: room} = admission
    tenant = room.tenant_id
    id = room.room_id
    incarnation = room.incarnation_id

    case CallEngine.monitor_room_completion(tenant, id, incarnation) do
      {:ok, monitor} ->
        admission = %{admission | completion: monitor}
        bind_authority(scope, run, options, admission, token)

      {:error, reason} ->
        _ = CallEngine.cancel_call_admission(tenant, id, incarnation, token)
        {:error, reason, admission}
    end
  end

  defp bind_authority(scope, run, options, admission, token) do
    %{tenant_id: tenant, room_id: id, incarnation_id: incarnation} = admission.room

    case CallEngine.monitor_room(tenant, id, incarnation) do
      {:ok, monitor} ->
        admission = %{admission | authority: monitor}

        with {:ok, active} <- Control.activate(scope, run, id, incarnation, options),
             :ok <- CallEngine.admit_call(tenant, id, incarnation, token),
             {:ok, session} <- issue(admission, active, options) do
          {:ok, active, %{admission | session: session}}
        else
          {:error, reason} ->
            _ = CallEngine.cancel_call_admission(tenant, id, incarnation, token)
            {:error, reason, admission}
        end

      {:error, reason} ->
        _ = CallEngine.cancel_call_admission(tenant, id, incarnation, token)
        {:error, reason, admission}
    end
  end

  defp issue(admission, run, options) do
    %{room: room, plan: plan} = admission

    ttl =
      min(
        Keyword.get(options, :dialer_offer_timeout_ms, 30_000),
        DateTime.diff(run.expires_at, DateTime.utc_now(), :millisecond)
      )

    if ttl > 0 do
      SessionSupervisor.issue(
        [
          tenant_id: room.tenant_id,
          actor_id: plan.actor_id,
          room_id: room.room_id,
          incarnation_id: room.incarnation_id,
          participant_id: admission.caller,
          tool_visibility: plan.tool_visibility,
          dialer: {self(), admission.proof}
        ],
        ttl
      )
    else
      {:error, :expired}
    end
  end

  def close(nil), do: :ok

  def close(%{session: session, room: room}) do
    _ = CallEngine.retire_dialer(room.tenant_id, room.room_id, room.incarnation_id)

    Task.Supervisor.start_child(Vxpipe.Gateway.AdmissionTaskSupervisor, fn ->
      if session,
        do: DynamicSupervisor.terminate_child(SessionSupervisor, session.admission_owner)

      _ = CallEngine.hangup_call(room.tenant_id, room.room_id, room.incarnation_id)
      MediaCleanup.stop_transport(room)
    end)
  catch
    :exit, _ -> :ok
  end
end

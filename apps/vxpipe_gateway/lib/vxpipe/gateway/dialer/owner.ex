defmodule Vxpipe.Gateway.Dialer.Owner do
  @moduledoc """
  One temporary owner for a reserved editor run. The controller outlives
  the room to answer authorized requests about its final, bounded result.
  """
  use GenServer, restart: :temporary

  alias Vxpipe.CallEngine.LiveInspection.Buffer
  alias Vxpipe.Calls.Dialer.{Control, Run}
  alias Vxpipe.Gateway.Dialer.Admission

  @reasons Run.reasons()
  @tasks Vxpipe.Gateway.AdmissionTaskSupervisor

  def start_link({_, run, _} = args) do
    GenServer.start_link(__MODULE__, args,
      name: {:via, Registry, {Vxpipe.Gateway.Dialer.Registry, run.run_id}}
    )
  end

  @impl true
  def init({scope, run, options}) do
    Process.send_after(self(), :expire, remaining(run.expires_at))

    state = %{
      run: run,
      scope: scope,
      options: options,
      media: :preparing,
      task: nil,
      admission: nil,
      monitors: %{},
      ready: false,
      activation_id: nil
    }

    {:ok, state, {:continue, :prepare}}
  end

  @impl true
  def handle_continue(:prepare, state) do
    %{scope: scope, run: run, options: options} = state
    task = Task.Supervisor.async(@tasks, fn -> Admission.prepare(scope, run, options) end)
    schedule_check(state)
    {:noreply, %{state | task: task}}
  end

  @impl true
  def handle_call({:editor, scope, :status}, _, %{scope: scope} = state) do
    {:reply, {:ok, Map.take(state, [:run, :media, :activation_id, :ready])}, state}
  end

  def handle_call(_, _, state), do: {:reply, {:error, :not_found}, state}

  @impl true
  def handle_cast({:reap, id}, %{run: %{id: id}} = state), do: {:noreply, check(state)}
  def handle_cast(_, state), do: {:noreply, state}

  @impl true
  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, launch(%{state | task: nil}, result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, stopping(%{state | task: nil}, :failed)}

  def handle_info({:DOWN, ref, :process, _, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} -> {:noreply, state}
      {kind, monitors} -> {:noreply, lost(%{state | monitors: monitors}, kind, reason)}
    end
  end

  def handle_info(
        {:dialer_room_ended, proof, pid, reason},
        %{admission: %{proof: proof, session: %{admission_owner: pid}}} = state
      )
      when is_reference(proof) do
    {:noreply, stopping(state, room_reason(reason))}
  end

  def handle_info(:check, state) do
    updated = check(state)
    if updated.run.state in [:starting, :active], do: schedule_check(updated)
    {:noreply, updated}
  end

  def handle_info(:finish, state), do: {:noreply, finish(state)}

  def handle_info(:expire, state) do
    cancel(state.task)
    {:stop, :normal, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def format_status(status), do: %{status | state: Map.take(status.state, [:media])}

  defp launch(state, {:error, reason}), do: stopping(state, reason)

  defp launch(state, {:ok, plan, runtime}) do
    case Admission.open(state.scope, state.run, state.options, plan, runtime) do
      {:ok, run, admission} ->
        state = watch(state, admission)
        %{state | run: run, media: :awaiting_offer}

      {:error, reason, admission} ->
        state |> watch(admission) |> stopping(reason)
    end
  end

  defp watch(state, nil), do: state

  defp watch(state, admission) do
    monitors = %{}

    monitors =
      if admission.authority,
        do: Map.put(monitors, admission.authority, :authority),
        else: monitors

    monitors =
      if admission.completion, do: Map.put(monitors, admission.completion, :tree), else: monitors

    monitors =
      if admission.session,
        do: Map.put(monitors, Process.monitor(admission.session.admission_owner), :session),
        else: monitors

    %{state | monitors: monitors, admission: admission}
  end

  defp check(%{run: %{state: phase}} = state) when phase in [:stopping, :ended], do: state

  defp check(state) do
    case Control.fetch(state.scope, state.run.id, state.options) do
      {:ok, run} ->
        cond do
          run.state in [:stopping, :ended] -> stopping(state, run.reason)
          Run.live?(run, DateTime.utc_now()) -> %{state | run: run}
          true -> stopping(state, :abandoned)
        end

      {:error, :forbidden} ->
        stopping(state, :revoked)

      {:error, :not_found} ->
        stopping(state, :expired)

      _ ->
        stopping(state, :unavailable)
    end
  end

  defp schedule_check(state) do
    interval = Keyword.get(state.options, :dialer_check_ms, 2_000)
    Process.send_after(self(), :check, min(interval, max(1, remaining(state.run.lease_until))))
  end

  defp remaining(date), do: max(0, DateTime.diff(date, DateTime.utc_now(), :millisecond))

  defp lost(%{media: :stopping} = state, _, _), do: finish(state)
  defp lost(state, :authority, reason), do: stopping(state, room_reason(reason))

  defp lost(state, kind, _) do
    # Observe the original authority DOWN, never infer death from a
    # snapshot timeout. The session also forwards an observed room exit.
    authority = state.admission.authority

    receive do
      {:DOWN, ^authority, :process, _, reason} ->
        stopping(%{state | monitors: Map.delete(state.monitors, authority)}, room_reason(reason))
    after
      0 -> stopping(state, lost_reason(kind, state.media))
    end
  end

  defp lost_reason(:tree, _), do: :failed
  defp lost_reason(:session, :awaiting_offer), do: :connection_timeout
  defp lost_reason(_, _), do: :disconnected

  defp room_reason({:shutdown, :maximum_duration_reached}), do: :limit
  defp room_reason({:shutdown, :startup_readiness_timeout}), do: :connection_timeout
  defp room_reason({:shutdown, {:startup_failure, _}}), do: :failed
  defp room_reason({:shutdown, _}), do: :remote_ended
  defp room_reason(:normal), do: :remote_ended
  defp room_reason(_), do: :failed

  defp stopping(%{media: media} = state, _) when media in [:stopping, :ended], do: state

  defp stopping(state, reason) do
    Admission.close(state.admission)
    cancel(state.task)
    reason = normalize(reason)

    run =
      case Control.withdraw(state.scope, state.run.id, reason, state.options) do
        {:ok, current} -> current
        _ -> %{state.run | state: :stopping, reason: reason}
      end

    finish(%{state | task: nil, media: :stopping, run: run, activation_id: nil, ready: false})
  end

  defp finish(%{media: :stopping, monitors: monitors} = state) when map_size(monitors) == 0 do
    if state.admission, do: Buffer.seal(state.admission.buffer)

    case Control.finish(state.run, state.run.reason, state.options) do
      {:ok, run} ->
        admission =
          if state.admission, do: %{state.admission | plan: nil, session: nil, proof: nil}

        %{state | media: :ended, run: run, admission: admission}

      _ ->
        Process.send_after(self(), :finish, 500)
        state
    end
  end

  defp finish(state), do: state

  defp cancel(nil), do: :ok
  defp cancel(task), do: Task.shutdown(task, :brutal_kill)

  defp normalize(:forbidden), do: :revoked
  defp normalize(reason) when reason in @reasons, do: reason
  defp normalize(_), do: :failed
end

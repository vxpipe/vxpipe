defmodule Vxpipe.Gateway.Dialer.Owner do
  @moduledoc """
  One temporary owner for a reserved editor run. The controller outlives
  the room to answer authorized requests about its final, bounded result.
  """
  use GenServer, restart: :temporary

  alias Vxpipe.CallEngine.LiveInspection.Buffer
  alias Vxpipe.Calls.Dialer.{Control, Run}
  alias Vxpipe.Gateway.Dialer.{Admission, Callback, Keypad, Media, Observer}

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
      peer: nil,
      connection: nil,
      connected_once: false,
      offer_from: nil,
      observer: %Observer{},
      keys: Keypad.new(run.run_id)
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
    {:reply, {:ok, Media.status(state)}, state}
  end

  def handle_call({:editor, scope, {:offer, offer}}, from, %{scope: scope} = state) do
    offer(check(state), offer, from)
  end

  def handle_call({:editor, scope, {:press, command}}, _, %{scope: scope} = state) do
    Media.press(state, command, &check/1)
  end

  def handle_call({:editor, scope, {:receipt, id}}, _, %{scope: scope} = state) do
    Media.key_status(state, id)
  end

  def handle_call({:editor, scope, {:listen, cursor, caller}}, _, %{scope: scope} = state) do
    {reply, observer} = Observer.listen(state.observer, cursor, caller)
    {:reply, reply, %{state | observer: observer}}
  end

  def handle_call({:editor, scope, :version}, _, %{scope: scope} = state),
    do: {:reply, {:ok, {state.observer.revision, state.run.state}}, state}

  def handle_call({:editor, scope, {:inspection, version, usage}}, _, %{scope: scope} = state) do
    state = check(state)

    if Observer.current?(version, state.observer.revision, state.run.state) do
      buffer = state.admission && state.admission.buffer
      {reply, observer} = Observer.read(state.observer, state.run, buffer, usage)
      {:reply, reply, %{state | observer: observer}}
    else
      {:reply, :changed, state}
    end
  end

  def handle_call({:retire_review, id}, _, %{run: %{id: id}, media: :ended} = state),
    do: {:stop, :normal, :ok, state}

  def handle_call({:editor, scope, :discard}, _, %{scope: scope} = state) do
    case check(state) do
      %{media: :ended} = ended ->
        {:stop, :normal, :ok, ended}

      %{media: :stopping} = stopping ->
        {:reply, :ok, %{stopping | observer: Observer.discard(stopping.observer)}}

      active ->
        {:reply, {:error, :in_progress}, active}
    end
  end

  def handle_call(:callback_binding, {pid, _}, state) when node(pid) == node() do
    state = check(state)
    {:reply, Callback.binding(state), state}
  end

  def handle_call(_, _, state), do: {:reply, {:error, :not_found}, state}

  @impl true
  def handle_cast({:reap, id}, %{run: %{id: id}} = state), do: {:noreply, check(state)}

  def handle_cast({:release, ref}, state),
    do: {:noreply, %{state | observer: Observer.release(state.observer, ref)}}

  def handle_cast(_, state), do: {:noreply, state}

  @impl true
  def handle_info({ref, result}, %{media: :negotiating, task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, negotiated(%{state | task: nil}, result)}
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, launch(%{state | task: nil}, result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, stopping(%{state | task: nil}, :failed)}

  def handle_info({:DOWN, ref, :process, _, _}, %{observer: %{listener: {_, ref}}} = state) do
    {:noreply, %{state | observer: Observer.release(state.observer, ref)}}
  end

  def handle_info({:dialer_changed, pid}, %{admission: %{buffer: pid}} = state) do
    {:noreply, %{state | observer: Observer.changed(state.observer)}}
  end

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
    {:noreply, stopping(state, room_reason(state.media, reason))}
  end

  def handle_info(
        {:dialer_transport, proof, pid, transport},
        %{admission: %{proof: proof, session: %{admission_owner: pid}}} = state
      )
      when is_reference(proof) and is_pid(transport) do
    {:noreply, monitor(state, transport, :transport)}
  end

  def handle_info(
        {:dialer_media, proof, peer, id, event},
        %{admission: %{proof: proof}} = state
      )
      when is_reference(proof) and is_pid(peer) do
    live = state.run.state == :active and is_binary(state.connection)

    if Media.signal?(live, state.connection, id, state.peer, peer) do
      state = if is_nil(state.peer), do: monitor(%{state | peer: peer}, peer, :peer), else: state
      {:noreply, media_event(state, event)}
    else
      {:noreply, state}
    end
  end

  def handle_info(:check, state) do
    updated = check(state)
    if updated.run.state in [:starting, :active], do: schedule_check(updated)
    {:noreply, updated}
  end

  def handle_info(:confirm_media, %{media: :connecting} = state),
    do: {:noreply, confirm_media(state)}

  def handle_info(:review_access, state) do
    case Control.fetch(state.scope, state.run.id, state.options) do
      {:error, reason} when reason in [:forbidden, :not_found] ->
        {:stop, :normal, state}

      _ ->
        schedule_review(state)
        {:noreply, state}
    end
  end

  def handle_info(:finish, state), do: {:noreply, finish(state)}

  def handle_info(:expire, state) do
    cancel(state.task)
    {:stop, :normal, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def format_status(status), do: %{status | state: Map.take(status.state, [:media])}

  defp offer(%{media: :awaiting_offer} = state, description, from) do
    %{admission: admission, options: options} = state
    task = Task.Supervisor.async(@tasks, fn -> Media.accept(admission, description, options) end)
    {:noreply, %{state | task: task, offer_from: from, media: :negotiating}}
  end

  defp offer(%{media: media} = state, _, _) when media in [:ended, :stopping, :preparing],
    do: {:reply, {:error, :not_connected}, state}

  defp offer(state, _, _), do: {:reply, {:error, :already_claimed}, state}

  defp negotiated(state, {:ok, id, answer}) do
    case check(state) do
      %{media: :negotiating} = state ->
        GenServer.reply(state.offer_from, {:ok, answer})
        %{state | offer_from: nil, connection: id, media: :connecting}

      stopped ->
        stopped
    end
  end

  defp negotiated(state, _), do: stopping(state, :media_failed)

  defp monitor(state, pid, kind),
    do: %{state | monitors: Map.put(state.monitors, Process.monitor(pid), kind)}

  defp media_event(%{connected_once: false} = state, :connected),
    do: confirm_media(%{state | media: :connecting})

  defp media_event(state, :connected), do: %{state | media: :connected}
  defp media_event(state, :ready), do: %{state | ready: true}
  defp media_event(state, :disconnected), do: %{state | media: :interrupted}

  defp media_event(state, event) when event in [:failed, :closed],
    do: stopping(state, :disconnected)

  defp media_event(state, _), do: state

  # A transport can connect without a microphone. Only retire the previous
  # result once both directions and the attached caller pass the same check
  # used to enable input. Entry need not have answered client-ready yet.
  defp confirm_media(state) do
    connected = %{state | media: :connected}

    if Media.activation(connected) do
      case Control.replace_reviews(state.scope, state.run, state.options) do
        {:ok, retired} ->
          Enum.each(retired, &Vxpipe.Gateway.Dialer.retire_review/1)
          %{connected | connected_once: true}

        {:error, reason} ->
          stopping(state, reason)
      end
    else
      Process.send_after(self(), :confirm_media, 100)
      state
    end
  end

  defp launch(state, {:error, reason}), do: stopping(state, reason)

  defp launch(state, {:ok, plan, runtime}) do
    case Admission.open(state.scope, state.run, state.options, plan, runtime) do
      {:ok, run, admission} ->
        state = watch(state, admission)
        %{state | run: run, media: :awaiting_offer, observer: Observer.new(plan)}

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

  defp schedule_review(state) do
    interval = Keyword.get(state.options, :dialer_check_ms, 10_000)
    Process.send_after(self(), :review_access, interval)
  end

  defp remaining(date), do: max(0, DateTime.diff(date, DateTime.utc_now(), :millisecond))

  defp lost(%{media: :stopping} = state, _, _), do: finish(state)
  defp lost(state, :authority, reason), do: stopping(state, room_reason(state.media, reason))

  defp lost(state, kind, _) do
    # Observe the original authority DOWN, never infer death from a
    # snapshot timeout. The session also forwards an observed room exit.
    authority = state.admission.authority

    receive do
      {:DOWN, ^authority, :process, _, reason} ->
        stopping(
          %{state | monitors: Map.delete(state.monitors, authority)},
          room_reason(state.media, reason)
        )
    after
      0 -> stopping(state, lost_reason(kind, state.media))
    end
  end

  defp lost_reason(_, :negotiating), do: :media_failed
  defp lost_reason(:tree, _), do: :failed
  defp lost_reason(:session, :awaiting_offer), do: :connection_timeout
  defp lost_reason(_, _), do: :disconnected

  # Losing the final attached caller cancels startup. The room monitor can
  # arrive before negotiate/2 returns or before the transport goes down.
  defp room_reason(media, {:shutdown, {:startup_failure, :caller_disconnected}}),
    do: lost_reason(:peer, media)

  defp room_reason(_, {:shutdown, {:startup_failure, _}}), do: :failed
  defp room_reason(_, {:shutdown, reason}), do: shutdown_reason(reason)
  defp room_reason(_, :normal), do: :remote_ended
  defp room_reason(_, _), do: :failed

  @doc false
  def shutdown_reason(reason) do
    case reason do
      :no_key_pressed -> :no_key_pressed
      :maximum_duration_reached -> :limit
      :startup_readiness_timeout -> :connection_timeout
      _ -> :remote_ended
    end
  end

  defp stopping(%{media: media} = state, _) when media in [:stopping, :ended], do: state

  defp stopping(state, reason) do
    Admission.close(state.admission)
    cancel(state.task)
    if state.offer_from, do: GenServer.reply(state.offer_from, {:error, :media_failed})
    reason = normalize(reason)

    run =
      case Control.withdraw(state.scope, state.run.id, reason, state.options) do
        {:ok, current} -> current
        _ -> %{state.run | state: :stopping, reason: reason}
      end

    finish(%{state | task: nil, media: :stopping, run: run, offer_from: nil, ready: false})
  end

  defp finish(%{media: :stopping, monitors: monitors} = state) when map_size(monitors) == 0 do
    if state.admission, do: Buffer.seal(state.admission.buffer)

    case Control.finish(state.run, state.run.reason, state.options) do
      {:ok, run} ->
        admission =
          if state.admission, do: %{state.admission | plan: nil, session: nil, proof: nil}

        if state.observer.discarded or run.reason == :revoked or is_nil(state.observer.metadata),
          do: send(self(), :expire),
          else: schedule_review(state)

        %{
          state
          | media: :ended,
            observer: Observer.changed(state.observer),
            run: run,
            admission: admission,
            keys: Keypad.seal(Media.reconcile(state)),
            connection: nil,
            peer: nil
        }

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

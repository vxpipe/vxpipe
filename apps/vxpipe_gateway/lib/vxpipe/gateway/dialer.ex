defmodule Vxpipe.Gateway.Dialer do
  @moduledoc """
  Private editor calls. Only the transaction that creates a reservation
  launches its owner. All later requests follow that original node.
  """
  alias Vxpipe.CallEngine
  alias Vxpipe.Calls.Dialer.{Control, Run, Usage}
  alias Vxpipe.Gateway.Dialer.{MediaCleanup, Observer, Owner}

  defdelegate prepare(scope, options), to: Control

  def start(scope, id, options) do
    case Control.reserve(scope, id, options) do
      {:ok, run, :existing} -> {:ok, run}
      {:ok, run, :new} -> launch(scope, run, options)
      error -> error
    end
  end

  defp launch(scope, run, options) do
    case DynamicSupervisor.start_child(__MODULE__.Supervisor, {Owner, {scope, run, options}}) do
      {:ok, _owner} -> {:ok, run}
      {:error, _} -> Control.finish(run, :unavailable, options)
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def renew(scope, id, options) do
    with {:ok, run} <- Control.fetch(scope, id, options),
         true <- Run.live?(run, DateTime.utc_now()),
         {:ok, _} <- request(run, {:editor, scope, :status}) do
      Control.renew(scope, id, options)
    else
      false ->
        {:error, :lease_expired}

      {:error, :owner_lost} = result ->
        with {:ok, stopped} <- Control.withdraw(scope, id, :owner_lost, options),
             do: recover(stopped, options)

        result

      error ->
        error
    end
  end

  def stop(scope, id, reason, options) do
    with {:ok, run} <- Control.stop(scope, id, reason, options) do
      if run.state == :stopping, do: recover(run, options)
      {:ok, run}
    end
  end

  # Navigation revokes review in the same transaction that stops the run.
  # Promptly drop the local buffer too. Recovery and the owner recheck the
  # durable state even if the notification cannot reach the media node.
  def leave(scope, id, reason, options) do
    with {:ok, run} <- Control.leave(scope, id, reason, options) do
      if run.state == :stopping, do: recover(run, options)
      if run.run_id, do: request(run, {:editor, scope, :discard})
      :ok
    end
  end

  def offer(scope, id, %ExWebRTC.SessionDescription{type: :offer, sdp: sdp} = offer, options)
      when is_binary(sdp) and byte_size(sdp) in 1..131_072 do
    with {:ok, run} <- Control.fetch(scope, id, options),
         true <- Run.live?(run, DateTime.utc_now()) do
      request(run, {:editor, scope, {:offer, offer}})
    else
      false -> {:error, :not_connected}
      error -> error
    end
  end

  def offer(_, _, _, _), do: {:error, :invalid_offer}

  def press(scope, id, command, options),
    do: control(scope, id, {:press, command}, options)

  def key_status(scope, id, command_id, options),
    do: control(scope, id, {:receipt, command_id}, options)

  defp control(scope, id, operation, options) do
    with {:ok, run} <- Control.fetch(scope, id, options),
         true <- is_binary(run.run_id) do
      request(run, {:editor, scope, operation})
    else
      false -> {:error, :not_connected}
      error -> error
    end
  end

  # Only the repository-authenticated callback gets here. Resolve the
  # private writer on its own node. No browser session or plan crosses nodes.
  def respond(_context, owner, run_id, digest, id, fields) do
    route(owner, :respond_local, [run_id, digest, id, fields])
  end

  @doc false
  def respond_local(run_id, digest, id, fields) do
    with {:ok, run, pin, options} <- local(run_id, :callback_binding) do
      Vxpipe.Calls.VariablePatches.respond_dialer(digest, id, fields, run, pin, options)
    else
      {:error, :owner_lost} -> {:error, :expired}
      error -> error
    end
  end

  def observe(scope, id, cursor, options)
      when is_nil(cursor) or (is_integer(cursor) and cursor >= 0) do
    with {:ok, %{run_id: run_id} = run} when is_binary(run_id) <-
           Control.fetch(scope, id, options),
         interest = request(run, {:editor, scope, {:listen, cursor, self()}}),
         :ok <- Observer.wait(interest, 10_000),
         {:ok, view} <- inspection(scope, id, options, 1),
         {:ok, %{run_id: ^run_id}} <- Control.fetch(scope, id, options) do
      {:ok, view}
    else
      {:ok, _} ->
        {:error, :not_connected}

      {:error, :owner_lost} ->
        {:error, :not_found}

      {:error, :forbidden} = denied ->
        revoke_review(scope, id, options)
        denied

      error ->
        error
    end
  end

  def observe(_, _, _, _), do: {:error, :invalid_request}

  # Never block the room owner on a usage query. A delayed result must
  # not replace a newer read or cross the seal at the end of the call.
  defp inspection(scope, id, options, retries) do
    with {:ok, run} <- Control.fetch(scope, id, options),
         {:ok, version} <- request(run, {:editor, scope, :version}) do
      case request(run, {:editor, scope, {:inspection, version, usage(run, options)}}) do
        :changed when retries > 0 -> inspection(scope, id, options, retries - 1)
        :changed -> {:error, :unavailable}
        reply -> reply
      end
    end
  end

  @doc false
  def denied(scope, id, options) do
    if Control.current(scope, options) == {:error, :forbidden},
      do: revoke_review(scope, id, options)

    :ok
  end

  defp revoke_review(scope, id, options) do
    # Teardown still requires an exact match to the original login and tab.
    with {:ok, %{run_id: run_id} = run} when is_binary(run_id) <-
           Control.withdraw(scope, id, :revoked, options) do
      request(run, {:editor, scope, :discard})
    end
  end

  defp usage(run, options) do
    Usage.summary(run, options)
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def discard(scope, id, options) do
    with {:ok, run} <- Control.fetch(scope, id, options) do
      case run.state do
        phase when phase in [:stopping, :ended] and not is_nil(run.run_id) ->
          case request(run, {:editor, scope, :discard}) do
            {:error, :owner_lost} -> :ok
            result -> result
          end

        :ended ->
          :ok

        _ ->
          {:error, :in_progress}
      end
    end
  end

  @doc false
  def retire_review(run) do
    # The database rejects all reads immediately, even across a partition.
    # Notify the old owner too so it can promptly drop its sealed buffer.
    Task.Supervisor.start_child(Vxpipe.Gateway.AdmissionTaskSupervisor, fn ->
      request(run, {:retire_review, run.id})
    end)
  end

  def status(scope, id, options) do
    with {:ok, run} <- Control.fetch(scope, id, options) do
      case run.state do
        :prepared -> {:ok, idle(run, :idle)}
        :ended -> {:ok, idle(run, :ended)}
        :stopping -> {:ok, idle(run, :stopping)}
        _ -> live_status(scope, run, options)
      end
    end
  end

  defp live_status(scope, run, options) do
    if Run.live?(run, DateTime.utc_now()) do
      case request(run, {:editor, scope, :status}) do
        {:ok, %{run: %{state: phase}} = status} when phase == run.state ->
          {:ok, %{status | run: run}}

        {:error, :owner_lost} when run.state == :starting ->
          {:ok, idle(run, :preparing)}

        result ->
          result
      end
    else
      recover(run, options)
      {:ok, idle(run, :stopping)}
    end
  end

  defp idle(run, phase), do: %{run: run, media: phase, ready: false, activation_id: nil}

  defp request(run, operation), do: route(run.owner, :local, [run.run_id, operation])

  @doc false
  def local(run_id, operation) do
    case owner(run_id) do
      nil -> {:error, :owner_lost}
      pid -> GenServer.call(pid, operation, 8_000)
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp route(name, operation, args) do
    case Enum.find([node() | Node.list()], &(Atom.to_string(&1) == name)) do
      nil -> {:error, :unavailable}
      target when target == node() -> apply(__MODULE__, operation, args)
      target -> :erpc.call(target, __MODULE__, operation, args, 9_000)
    end
  catch
    _, _ -> {:error, :unavailable}
  end

  @doc false
  def recover(run, options \\ []) do
    Task.Supervisor.start_child(Vxpipe.Gateway.AdmissionTaskSupervisor, fn ->
      if recoverable?(run.state, Run.live?(run, DateTime.utc_now())) do
        case route(run.owner, :reap, [run]) do
          :retired -> Control.finish(run, :owner_lost, options)
          _ -> :ok
        end
      end
    end)
  end

  @doc false
  def recoverable?(state, live),
    do: state == :stopping or (state in [:starting, :active] and not live)

  @doc false
  def reap(run) do
    case owner(run.run_id) do
      nil -> orphaned(run)
      pid -> GenServer.cast(pid, {:reap, run.id})
    end
  end

  defp owner(id), do: GenServer.whereis({:via, Registry, {__MODULE__.Registry, id}})

  defp orphaned(%{room_id: nil}), do: :retired

  defp orphaned(run), do: MediaCleanup.confirm(run, retire_room(run))

  defp retire_room(run) do
    tenant = run.draft.tenant_key

    case CallEngine.monitor_room_completion(tenant, run.room_id, run.incarnation_id) do
      {:error, :room_unavailable} ->
        :retired

      {:ok, monitor} ->
        _ = CallEngine.hangup_call(tenant, run.room_id, run.incarnation_id)

        receive do
          {:DOWN, ^monitor, :process, _, _} -> :retired
        after
          2_000 -> :pending
        end
    end
  end
end

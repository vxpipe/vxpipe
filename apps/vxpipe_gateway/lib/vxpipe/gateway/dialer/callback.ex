defmodule Vxpipe.Gateway.Dialer.Callback do
  @moduledoc "Bind an authenticated data request to the original live editor and room."
  alias Vxpipe.Calls.Dialer.{Control, Run}

  # Leave external I/O and the variable writer outside the owner mailbox.
  def binding(%{run: run, admission: %{plan: plan}} = state) when not is_nil(plan) do
    if callback_target?(run.state, plan.origin, run.owner == Atom.to_string(node())) do
      pin_callback(state, plan)
    else
      {:error, :expired}
    end
  end

  def binding(_), do: {:error, :expired}

  @doc false
  def callback_target?(phase, origin, local),
    do: phase == :active and origin == :flow_editor_dialer and local

  defp pin_callback(state, plan) do
    pin = %{
      origin: plan.origin,
      participants:
        Map.new(plan.participants, fn {key, p} -> {key, %{participant_id: p.participant_id}} end),
      data_requests:
        Map.new(plan.data_requests, fn {key, request} ->
          {key, %{destination: request.destination}}
        end)
    }

    options = Keyword.take(state.options, [:data_request_repository, :variable_writer])

    guard =
      check(
        self(),
        state.scope,
        state.run,
        Keyword.take(state.options, [:dialer_repository, :dialer_authority])
      )

    {:ok, state.run, pin, Keyword.put(options, :dialer_check, guard)}
  end

  # The room writer must never call back into the owner mailbox. Its own
  # deadline still applies after waiting for this independent observation.
  defp check(owner, scope, run, options) do
    fn ->
      task =
        Task.Supervisor.async_nolink(Vxpipe.Gateway.AdmissionTaskSupervisor, fn ->
          Control.fetch(scope, run.id, options)
        end)

      case Task.yield(task, 600) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, current}} ->
          if current?(current, run, owner), do: :ok, else: {:error, :expired}

        {:ok, {:error, reason}} when reason in [:forbidden, :not_found] ->
          GenServer.cast(owner, {:reap, run.id})
          {:error, :expired}

        _ ->
          {:error, :unavailable}
      end
    end
  end

  defp current?(current, original, owner) do
    current.state == :active and current.run_id == original.run_id and
      current.owner == original.owner and current.room_id == original.room_id and
      current.incarnation_id == original.incarnation_id and Run.live?(current, DateTime.utc_now()) and
      Process.alive?(owner)
  end
end

defmodule Vxpipe.Gateway.Dialer.Staff do
  @moduledoc """
  Private leg lifetime and metering. The room still owns staff admission,
  ringing, briefing and fallback. The leg keeps its own hard stop even if
  the browser, room and owner are already gone.
  """
  @behaviour Vxpipe.Gateway.Telephony.UsageReporter

  alias Vxpipe.CallEngine.Telephony.Submission
  alias Vxpipe.Calls.Dialer.{Run, Transfers}
  alias Vxpipe.Gateway.Telephony.{DialSupervisor, DirectOwner, OutgoingLegIdentity}

  def bind(%{dialer: nil, request: %{dialer_operation: nil}} = state), do: {:ok, state}

  def bind(%{dialer: opts, cleanup_scope: nil} = state) when is_list(opts) do
    clock = Keyword.get(opts, :clock, &DateTime.utc_now/0)

    with meter when is_pid(meter) <- opts[:meter],
         {:ok, claim} <- Transfers.register(opts, opts[:run_id], state.request, state.leg_id),
         true <- Run.live?(claim, clock.()) do
      scope =
        Map.merge(claim, %{
          clock: clock,
          meter: meter,
          permit: :atomics.new(1, []),
          owner: state.request.room_owner,
          ring: state.request.ring_timeout_ms || 30_000
        })

      arm(scope)

      usage =
        Keyword.put(state.usage_options, :usage_reporter, {__MODULE__, {meter, claim.expires_at}})

      {:ok, %{state | dialer: scope, usage_options: usage}}
    else
      _ -> {:error, :outbound_connection_unavailable}
    end
  catch
    _, _ -> {:error, :outbound_connection_unavailable}
  end

  def bind(_), do: {:error, :outbound_connection_unavailable}

  @impl true
  def report({meter, deadline}, observations) do
    send(meter, {:dialer_usage, deadline, observations})
    :ok
  end

  def arm(%{expires_at: deadline, clock: clock}) do
    ms = max(DateTime.diff(deadline, clock.(), :millisecond), 0)
    Process.send_after(self(), :dialer_cutoff, ms)
  end

  def expired?(%{expires_at: deadline, clock: clock}),
    do: not DateTime.before?(clock.(), deadline)

  def expired?(_), do: false

  @doc false
  def keep_for_hangup?(private, reason), do: private and reason == :media_admission_not_found

  def media_lifetime(nil), do: nil
  def media_lifetime(%{owner: owner, expires_at: deadline}), do: {owner, deadline}

  def submission(%{dialer: nil}), do: nil

  def submission(state) do
    deadline =
      case state.staff_ring do
        {deadline, _timer} -> deadline
        nil -> state.deadline_ms
      end

    Map.merge(state.dialer, %{deadline: deadline, monotonic_clock: state.monotonic_clock})
  end

  # Cancellation and the last pre-dispatch check compete for one permission.
  def cancel(%{dialer: %{permit: permit}}), do: :atomics.compare_exchange(permit, 1, 0, 2)
  def cancel(_), do: :ok

  # Run on the submission worker immediately before the provider call.
  def prepare(nil, _, dial), do: {:ok, dial}

  def prepare(scope, service, dial) do
    now = scope.clock.()
    left = DateTime.diff(scope.expires_at, now, :second)

    with true <-
           dispatch?(
             Run.live?(scope, now),
             Process.alive?(scope.owner),
             Process.alive?(scope.meter)
           ),
         {:ok, limits} <- limits(service, left, scope.ring),
         true <- is_nil(scope.deadline) or scope.monotonic_clock.() < scope.deadline,
         :ok <- :atomics.compare_exchange(scope.permit, 1, 0, 1) do
      {:ok, %{dial | limits: limits}}
    else
      _ -> {:error, :outbound_connection_unavailable}
    end
  end

  @doc false
  def dispatch?(live, room, meter), do: live and room and meter

  # Direct SIP signaling is terminated locally. For HTTP carriers allow
  # for the entire ring interval and a five-second setup margin. Telnyx
  # requires a minimum 30-second answered limit and five-second timeout.
  defp limits(%{transport: :direct}, _, _), do: {:ok, nil}

  defp limits(service, left, requested_ms) do
    minimum = if service.identity.provider == :telnyx, do: 30, else: 1
    ring = min(div(requested_ms, 1_000), left - minimum - 5)

    if ring >= 5,
      do: {:ok, %{ring: ring, answered: left - ring - 5}},
      else: {:error, :expired}
  end

  def retire(state, message) do
    if state.status != :ended and state.dial_dispatched? do
      :telemetry.execute([:vxpipe, :dialer, :unconfirmed_termination], %{count: 1}, %{})

      case cutoff_end(state.end_worker, state.commands_drained?, state.end_accepted?) do
        {:finish, observer} -> DialSupervisor.finish_end(observer)
        :send -> last_hangup(state, message)
        :skip -> :ok
      end
    end

    :ok
  end

  @doc false
  def cutoff_end({observer, _}, _, _), do: {:finish, observer}
  def cutoff_end(nil, true, false), do: :send
  def cutoff_end(nil, _, _), do: :skip

  defp last_hangup(%{direct_owner: {_, _} = peer} = state, _),
    do: DirectOwner.request_end(peer, state.binding, :transfer_cancelled)

  defp last_hangup(%{carrier_control_id: id} = state, _) when is_binary(id),
    do: DialSupervisor.final_end(state.service, state.leg_id, id)

  # A bound result may be the first evidence of a carrier handle. At the
  # cutoff it can only complete cleanup, never attach or resume the call.
  defp last_hangup(
         %{dial_worker: {worker, _}} = state,
         {:outgoing_dial_result, worker, {:ok, %Submission{} = result}}
       ) do
    case {state.service.transport, result} do
      {:direct, %{owner: peer, remote_attempt_id: attempt}}
      when is_pid(peer) and is_binary(attempt) ->
        send(peer, {:telephony_end, self(), attempt, :transfer_cancelled})

      {:web, %{provider_call_control_id: id}} when is_binary(id) ->
        DialSupervisor.final_end(state.service, state.leg_id, id)

      _ ->
        :ok
    end
  end

  defp last_hangup(%{service: %{transport: :web}} = state, {:event, %{kind: kind} = event})
       when kind in [:outgoing, :answered] do
    with {:ok, binding} <-
           OutgoingLegIdentity.from_event(
             event,
             state.leg_id,
             state.request,
             state.service,
             self()
           ) do
      DialSupervisor.final_end(state.service, state.leg_id, binding.provider_call_control_id)
    end
  end

  defp last_hangup(_, _), do: :ok
end

defmodule Vxpipe.Gateway.Telephony.IncomingCancellation do
  @moduledoc false

  import Vxpipe.Gateway.Telephony.CallIngressBackend, only: [call_backend: 3]

  # One leg owns one admission token. Its cancellation can finish before the
  # room monitor fires. Only DOWN proves that the room has actually stopped.
  def cancel(state, reason) do
    if required?(
         state.incarnation_id,
         state.cancelled_incarnation_id,
         state.room_closed?,
         reason
       ) do
      case call_backend(state.backend, :cancel_incoming, [state.claim, state.token, reason]) do
        :ok -> {:ok, %{state | cancelled_incarnation_id: state.incarnation_id}}
        error -> {error, state}
      end
    else
      {:ok, state}
    end
  end

  # A room shutdown may retry a failed cleanup. A later carrier hangup
  # only needs to acknowledge the shutdown the leg has already observed.
  def required?(incarnation, cancelled, closed?, reason) do
    not is_nil(incarnation) and incarnation !== cancelled and
      not (closed? and reason == :carrier_ended)
  end
end

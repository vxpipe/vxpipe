defmodule Vxpipe.Calls.Dialer.Transfers do
  @moduledoc """
  Reserve a single provider operation for a transfer command. Only opaque
  identifiers reach storage. The existing configured service resolves the
  actual addresses and handles verified carrier callbacks.
  """

  alias Vxpipe.CallEngine.Telephony.OutboundLegRequest
  alias Vxpipe.Calls.Repositories

  @callback claim(term(), map()) :: {:ok, map()} | {:error, atom()}

  def register(
        options,
        run_id,
        %OutboundLegRequest{dialer_operation: <<_::256>> = op, room_owner: room_owner} = request,
        leg_id
      )
      when is_pid(room_owner) and is_binary(leg_id) and byte_size(leg_id) in 1..128 do
    with true <- allowed?(request.purpose, run_id == request.call_id, request.from),
         true <- OutboundLegRequest.valid?(request),
         {:ok, store} <- Repositories.fetch(options, :dialer_transfer_repository) do
      registration =
        request
        |> Map.take([:tenant_id, :room_id, :incarnation_id, :participant_id, :service_id])
        |> Map.merge(%{
          leg_id: leg_id,
          run_id: run_id,
          operation: op,
          owner: Atom.to_string(node(room_owner))
        })

      Repositories.call(store, :claim, [registration])
    else
      _ -> {:error, :not_found}
    end
  end

  def register(_, _, _, _), do: {:error, :not_found}

  @doc false
  def allowed?(purpose, run, from),
    do: purpose == :transfer and run and from != "+1234567890"
end

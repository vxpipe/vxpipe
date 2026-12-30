defmodule Vxpipe.Gateway.Telephony.OutgoingLegRegistration do
  @moduledoc "Registers a verified outgoing carrier identity and binds media in the leg owner's process."

  alias Vxpipe.Gateway.Dialer.Staff

  alias Vxpipe.Gateway.Telephony.{
    IngressIdentity,
    IngressRegistration,
    LegRegistry,
    MediaAdmission,
    MediaBinding
  }

  def bind(%{carrier_control_id: known}, %MediaBinding{
        provider_call_control_id: received
      })
      when not is_nil(known) and known != received,
      do: {:error, :telephony_leg_mismatch}

  def bind(state, %MediaBinding{} = binding) do
    key =
      IngressIdentity.leg_key(
        state.service.identity,
        binding.remote_attempt_id || binding.provider_call_leg_id
      )

    case Registry.register(LegRegistry, key, {:outgoing, state.service}) do
      {:ok, _owner} ->
        case IngressRegistration.register(
               state.service,
               binding.provider_call_leg_id,
               :outgoing
             ) do
          {:ok, ingress_keys} ->
            bind_registered(state, [key | ingress_keys], binding)

          {:error, _reason} ->
            Registry.unregister(LegRegistry, key)
            {:error, :telephony_leg_already_owned}
        end

      {:error, {:already_registered, _owner}} ->
        {:error, :telephony_leg_already_owned}
    end
  end

  defp bind_registered(%{cancel_reason: reason}, _keys, _binding) when not is_nil(reason), do: :ok

  defp bind_registered(%{service: %{transport: :direct}}, _keys, _binding), do: :ok

  defp bind_registered(state, keys, binding) do
    case MediaAdmission.bind(state.media_admission, binding) do
      :ok ->
        :ok

      {:error, reason} ->
        # A verified late callback may be the only source of the control
        # ID. Retain the identity for cancellation without admitting media.
        if Staff.keep_for_hangup?(not is_nil(state.dialer), reason) do
          send(self(), :abandon)
          :ok
        else
          Enum.each(keys, &Registry.unregister(LegRegistry, &1))
          {:error, reason}
        end
    end
  end
end

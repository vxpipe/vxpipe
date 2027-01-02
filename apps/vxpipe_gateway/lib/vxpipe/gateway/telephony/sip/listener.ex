defmodule Vxpipe.Gateway.Telephony.SIP.Listener do
  @moduledoc false

  def listen(account, peers, binding \\ nil) do
    entries = Application.get_env(:vxpipe_gateway, :sip_entry_limit)
    pending = Application.get_env(:vxpipe_gateway, :sip_pending_limit)
    Sipper.listen(account, self(), options(peers, binding, entries, pending))
  end

  @doc false
  def options(peers, binding, entries, pending) do
    base = [peers: peers, routing: :loose_proxy]

    base
    |> put_option(:binding, binding)
    |> put_option(:entry_limit, entries)
    |> put_option(:pending_limit, pending)
  end

  defp put_option(options, _key, nil), do: options
  defp put_option(options, key, value), do: [{key, value} | options]
end

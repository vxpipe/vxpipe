defmodule Vxpipe.Gateway.Telephony.SIP.Listener do
  @moduledoc false

  def listen(account, peers, binding \\ nil) do
    limit = Application.get_env(:vxpipe_gateway, :sip_entry_limit)
    Sipper.listen(account, self(), options(peers, binding, limit))
  end

  @doc false
  def options(peers, binding, limit) do
    base = [peers: peers, routing: :loose_proxy]
    listener = if is_nil(binding), do: base, else: [{:binding, binding} | base]
    if is_nil(limit), do: listener, else: [{:entry_limit, limit} | listener]
  end
end

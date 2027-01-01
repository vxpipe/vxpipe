defmodule Vxpipe.Gateway.Telephony.SIP.ListenerLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Telephony.SIP.Listener

  @moduletag :laws

  # Runtime parsing bounds the limit. Peers and registration bindings are opaque here.
  laws "capacity only changes the incoming entry budget" do
    law(default_options(),
      expects: Listener.options([:peer], nil, nil) == [peers: [:peer], routing: :loose_proxy]
    )

    law(registered_default(),
      expects:
        Listener.options([:peer], :grant, nil) ==
          [binding: :grant, peers: [:peer], routing: :loose_proxy]
    )

    law(local_limit(),
      expects:
        Listener.options([:peer], nil, 1) == [
          entry_limit: 1,
          peers: [:peer],
          routing: :loose_proxy
        ]
    )

    law(registered_limit(),
      expects:
        Listener.options([:peer], :grant, 1000) ==
          [entry_limit: 1000, binding: :grant, peers: [:peer], routing: :loose_proxy]
    )
  end
end
